#include "../../plugin/ios/src/open_channel.h"
#include <cassert>
#include <iostream>
using namespace blelink;
struct Endpoint {
    OpenChannel channel; Bytes greeting, received; std::string error; unsigned messages = 0;
    Endpoint() {
        channel.onHello = [&](const Bytes &b) { greeting = b; return true; };
        channel.onMessage = [&](const Bytes &b) { received = b; ++messages; return true; };
        channel.onError = [&](const char *r) { error = r; };
    }
};
bool transfer(Endpoint &a, Endpoint &b, double now, size_t limit = 20) {
    const auto *frame = a.channel.next(limit, now);
    if (!frame) return false;
    auto data = *frame;
    a.channel.submitted(now); b.channel.receive(data, now); a.channel.complete(true, now); return true;
}
void drain(Endpoint &a, Endpoint &b, size_t limit = 20) {
    unsigned count = 0;
    while (true) {
        bool moved = transfer(a,b,1,limit); moved = transfer(b,a,1,limit) || moved;
        if (!moved) break;
        assert(++count < 150000);
    }
}
int main() {
    Endpoint fixture;
    assert(fixture.channel.enqueue({0x41,0x42},true));
    assert(*fixture.channel.next(20,0)==(Bytes{2,0,0,0,0,0x41,0x42}));
    fixture.channel.submitted(0); fixture.channel.complete(true,0);
    assert(fixture.channel.enqueue({0xff}));
    assert(*fixture.channel.next(20,0)==(Bytes{4,0,0,0,1,0xff}));
    Endpoint a,b;
    assert(a.channel.enqueue(Bytes(22,42),true)); assert(b.channel.enqueue({1},true)); drain(a,b);
    assert(b.greeting == Bytes(22,42)); assert(a.greeting == Bytes{1});
    Bytes large(MAX_MESSAGE); for (size_t i = 0; i < large.size(); ++i) large[i] = uint8_t(i);
    assert(a.channel.enqueue(large)); assert(b.channel.enqueue({3,4,5}));
    drain(a,b); assert(b.received == large); assert((a.received == Bytes{3,4,5}));
    assert(a.channel.reservedSlots()==0 && b.channel.reservedSlots()==0);
    assert(a.channel.enqueue({})); drain(a,b,512); assert(b.received.empty() && b.messages==2);
    for (size_t i=0;i<MAX_MESSAGES;++i) assert(a.channel.enqueue({}));
    assert(!a.channel.enqueue({})); drain(a,b,512);
    assert(a.channel.reservedSlots()==0);
    Endpoint c; c.channel.receive(header(2, 1),0); assert(c.error=="protocol_error");
    Endpoint d; assert(d.channel.enqueue({1},true)); auto first=*d.channel.next(20,0);
    d.channel.rejected(0); assert(!d.channel.next(20,.01)); assert(*d.channel.next(20,.1)==first);
    d.channel.submitted(.1); d.channel.tick(8.2); assert(d.error=="send_timeout");
    Endpoint e; e.channel.receive(header(2,0),0); assert(e.channel.enqueue({1}));
    auto f=*e.channel.next(20,0); assert(f[0]==4); e.channel.submitted(0); e.channel.complete(true,0);
    e.channel.tick(21); assert(e.error=="ack_timeout");
    Endpoint g; auto h=header(1,0); h.push_back(1); g.channel.receive(h,1); g.channel.tick(17); assert(g.error=="assembly_timeout");
    Endpoint j; j.channel.receive(header(2,0),0); j.channel.onMessage=[](const Bytes&){return false;};
    j.channel.receive(header(4,1),1); assert(j.error=="event_queue_full" && !j.channel.next(20,1));
    std::cout << "iOS Open Mode protocol tests passed\n";
}
