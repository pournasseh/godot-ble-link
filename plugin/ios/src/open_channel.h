#pragma once
#include <algorithm>
#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <optional>
#include <string>
#include <vector>

// Open Mode v2 wire contract (PROTOCOL.md). All calls on a single owner queue.
namespace blelink {
using Bytes = std::vector<uint8_t>;
inline constexpr size_t MAX_INFO = 22, MAX_MESSAGE = 1u << 20, MAX_BYTES = 2 * MAX_MESSAGE;
inline constexpr size_t MAX_MESSAGES = 128, MAX_ACKS = 128;
inline uint32_t sequence(const Bytes &f) {
    return (uint32_t(f[1]) << 24) | (uint32_t(f[2]) << 16) | (uint32_t(f[3]) << 8) | f[4];
}
inline Bytes header(uint8_t kind, uint32_t seq) {
    return {kind, uint8_t(seq >> 24), uint8_t(seq >> 16), uint8_t(seq >> 8), uint8_t(seq)};
}
class OpenChannel {
    struct Message { Bytes bytes; size_t offset = 0; bool hello = false; };
    struct Pending { size_t bytes; double deadline = 0; };
    std::deque<Message> sendq;
    std::deque<uint32_t> ackq;
    std::map<uint32_t, Pending> waiting;
    std::optional<Bytes> frame;
    std::optional<size_t> frameReservation;
    uint32_t outseq = 0, inseq = 0;
    Bytes incoming;
    bool greeted = false, inFlight = false, failed = false, partial = false;
    size_t reserved = 0, slots = 0;
    double assemblyDeadline = 0, frameDeadline = 0, retryAt = 0;
    unsigned rejections = 0;
    void fail(const char *reason) {
        if (failed) return;
        failed = true;
        onError(reason);
    }
public:
    std::function<bool(const Bytes &)> onHello, onMessage;
    std::function<void(const char *)> onError;
    bool healthy() const { return !failed; }
    void reset() {
        sendq.clear(); ackq.clear(); waiting.clear(); frame.reset(); frameReservation.reset();
        outseq = inseq = 0; incoming = {}; greeted = inFlight = failed = partial = false;
        reserved = slots = 0; assemblyDeadline = frameDeadline = retryAt = 0; rejections = 0;
    }
    bool enqueue(Bytes data, bool hello = false) {
        if (failed || data.size() > (hello ? MAX_INFO : MAX_MESSAGE)) return false;
        if (!hello) {
            if (slots >= MAX_MESSAGES || data.size() > MAX_BYTES - reserved) return false;
            slots++; reserved += data.size();
        }
        sendq.push_back({std::move(data), 0, hello});
        return true;
    }
    size_t reservedBytes() const { return reserved; }
    size_t reservedSlots() const { return slots; }
    // Returns a stable frame until transport accepts it; no refragmenting on retry.
    const Bytes *next(size_t limit, double now) {
        if (failed || inFlight || now < retryAt) return nullptr;
        limit = std::min<size_t>(512, limit);
        if (limit < 20) { fail("transport_unavailable"); return nullptr; }
        if (frame) {
            if (frame->size() > limit) { fail("mtu_changed_during_retry"); return nullptr; }
            return &*frame;
        }
        if (!ackq.empty()) {
            frame = header(5, ackq.front()); ackq.pop_front();
        } else if (!sendq.empty()) {
            auto &m = sendq.front();
            size_t count = std::min(limit - 5, m.bytes.size() - m.offset);
            bool last = m.offset + count == m.bytes.size();
            frame = header(m.hello ? (last ? 2 : 1) : (last ? 4 : 3), outseq++);
            frame->insert(frame->end(), m.bytes.begin() + m.offset, m.bytes.begin() + m.offset + count);
            m.offset += count;
            if (last) {
                if (!m.hello) frameReservation = m.bytes.size();
                sendq.pop_front();
            }
        }
        return frame ? &*frame : nullptr;
    }
    void submitted(double now) {
        if (failed || !frame || inFlight) return;
        inFlight = true;
        frameDeadline = now + 8;
        if (frameReservation) waiting.emplace(sequence(*frame), Pending{*frameReservation, 0});
    }
    void rejected(double now) {
        if (failed || !frame || inFlight) return;
        if (++rejections >= 8) fail("send_rejected");
        else retryAt = now + .025 * rejections;
    }
    void complete(bool ok, double now) {
        if (failed || !inFlight || !frame) return;
        if (!ok) { fail("send_failed"); return; }
        if (frameReservation) {
            auto it = waiting.find(sequence(*frame));
            if (it != waiting.end()) it->second.deadline = now + 20;
        }
        frame.reset(); frameReservation.reset(); inFlight = false;
        frameDeadline = retryAt = 0; rejections = 0;
    }
    void receive(const Bytes &f, double now) {
        if (failed) return;
        if (f.size() < 5 || f.size() > 512) { fail("protocol_error"); return; }
        auto id = sequence(f);
        auto kind = f[0];
        if (kind == 5) {
            if (!greeted || f.size() != 5) { fail("bad_ack"); return; }
            auto it = waiting.find(id);
            if (it == waiting.end()) { fail("unexpected_ack"); return; }
            reserved -= it->second.bytes; slots--; waiting.erase(it); return;
        }
        bool hello = kind == 1 || kind == 2;
        bool end = kind == 2 || kind == 4;
        if (kind < 1 || kind > 4 || id != inseq || hello == greeted ||
            (!end && f.size() == 5) || f.size() - 5 > (hello ? MAX_INFO : MAX_MESSAGE) - incoming.size()) {
            fail("protocol_error"); return;
        }
        inseq++;
        incoming.insert(incoming.end(), f.begin() + 5, f.end());
        partial = !end;
        assemblyDeadline = partial ? now + 15 : 0;
        if (!end) return;
        Bytes data; data.swap(incoming);
        if (hello) {
            greeted = true;
            if (!onHello(data)) fail("event_queue_full");
        } else {
            if (ackq.size() >= MAX_ACKS) { fail("ack_queue_full"); return; }
            if (!onMessage(data)) { fail("event_queue_full"); return; }
            if (!failed) ackq.push_back(id);
        }
    }
    void tick(double now) {
        if (failed) return;
        if (inFlight && now >= frameDeadline) { fail("send_timeout"); return; }
        if (partial && now >= assemblyDeadline) { fail("assembly_timeout"); return; }
        for (const auto &item : waiting) {
            if (item.second.deadline && now >= item.second.deadline) { fail("ack_timeout"); return; }
        }
    }
};
}
