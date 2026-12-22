package io.blelink.godot

import kotlin.random.Random

fun main() {
    var passed = 0
    fun test(name: String, block: () -> Unit) {
        block(); passed++; println("PASS $name")
    }
    fun reject(block: () -> Unit) {
        check(runCatching(block).exceptionOrNull() is IllegalArgumentException)
    }
    fun greeted(): Pair<FrameCodec.Encoder, FrameCodec.Decoder> {
        val e = FrameCodec.Encoder(); val d = FrameCodec.Decoder()
        e.frames(ByteArray(22), true, 23).forEach { d.accept(it) }
        return e to d
    }
    test("iOS and Android Open Mode golden frames") {
        val encoder = FrameCodec.Encoder()
        check(encoder.frames(byteArrayOf(0x41, 0x42), true, 23).single().contentEquals(byteArrayOf(2, 0, 0, 0, 0, 0x41, 0x42)))
        check(encoder.frames(byteArrayOf(-1), false, 23).single().contentEquals(byteArrayOf(4, 0, 0, 0, 1, -1)))
    }
    test("cross-platform discovery metadata") { testDiscoveryBeacon() }
    test("22-byte greeting fits default MTU 23") {
        val e = FrameCodec.Encoder(); val d = FrameCodec.Decoder()
        val payload = ByteArray(22) { it.toByte() }
        val frames = e.frames(payload, true, 23)
        check(frames.size == 2 && frames.all { it.size <= 20 })
        check(d.accept(frames[0]) == null && d.partial)
        val result = d.accept(frames[1])!!
        check(result.hello && result.data.contentEquals(payload) && !d.partial)
    }
    for (mtu in listOf(23, 64, 185, 247, 517)) {
        test("round trips at MTU $mtu (empty, 1 byte, boundaries, 1 MiB)") {
            val e = FrameCodec.Encoder(); val d = FrameCodec.Decoder()
            e.frames(byteArrayOf(1), true, mtu).forEach { d.accept(it) }
            for (n in listOf(0, 1, 15, 16, 19, 20, 255, 4096, FrameCodec.MAX_MESSAGE)) {
                val data = Random(n).nextBytes(n)
                val frames = e.frames(data, false, mtu)
                var result: FrameCodec.Message? = null
                for ((index, frame) in frames.withIndex()) {
                    check(frame.size <= minOf(mtu - 3, 512))
                    result = d.accept(frame)
                    check((result != null) == (index == frames.lastIndex))
                }
                check(result!!.data.contentEquals(data) && !result.hello)
                check(result.id == FrameCodec.sequence(frames.last()))
            }
        }
    }
    test("missing fragment rejected") {
        val (e,d) = greeted(); val f = e.frames(ByteArray(100), false, 23)
        d.accept(f[0]); reject { d.accept(f[2]) }
    }
    test("duplicate fragment rejected") {
        val (e,d) = greeted(); val f = e.frames(ByteArray(100), false, 23)
        d.accept(f[0]); reject { d.accept(f[0]) }
    }
    test("out-of-order fragment rejected") {
        val (e,d) = greeted(); val f = e.frames(ByteArray(100), false, 23)
        reject { d.accept(f[1]) }
    }
    test("truncated header rejected") {
        reject { FrameCodec.Decoder().accept(byteArrayOf(1,0,0,0)) }
    }
    test("oversized frame rejected") {
        reject { FrameCodec.Decoder().accept(ByteArray(513)) }
    }
    test("data before greeting rejected") {
        reject { FrameCodec.Decoder().accept(FrameCodec.Encoder().frames(byteArrayOf(1), false, 23).first()) }
    }
    test("second greeting rejected") {
        val (e,d) = greeted(); reject { d.accept(e.frames(ByteArray(0), true, 23).first()) }
    }
    test("unknown frame type rejected") {
        val (e,d) = greeted(); val f = e.frames(ByteArray(0), false, 23).first(); f[0] = 99
        reject { d.accept(f) }
    }
    test("zero length non-final fragment rejected") {
        reject { FrameCodec.Decoder().accept(byteArrayOf(FrameCodec.HELLO_MORE,0,0,0,0)) }
    }
    test("oversized greeting rejected by encoder and decoder") {
        reject { FrameCodec.Encoder().frames(ByteArray(23), true, 23) }
        val frame = ByteArray(28); frame[0] = FrameCodec.HELLO_END
        reject { FrameCodec.Decoder().accept(frame) }
    }
    test("oversized message rejected by encoder and decoder") {
        val (e,d) = greeted(); reject { e.frames(ByteArray(FrameCodec.MAX_MESSAGE + 1), false, 517) }
        val f = e.frames(ByteArray(FrameCodec.MAX_MESSAGE), false, 517)
        f.last()[0] = FrameCodec.DATA_MORE
        f.forEach { d.accept(it) }
        reject { d.accept(e.frames(byteArrayOf(1), false, 517).first()) }
    }
    test("ACK identifier round trips, independent of data sequence") {
        val (e,d) = greeted(); val f = e.frames(ByteArray(40), false, 23)
        d.accept(f[0]); val ack = FrameCodec.ack(0x12345678)
        check(ack.size == 5 && ack[0] == FrameCodec.ACK && FrameCodec.sequence(ack) == 0x12345678)
        check(d.accept(f[1]) == null)
        check(d.accept(f[2])!!.data.size == 40)
        check(FrameCodec.sequence(FrameCodec.ack(-1)) == -1)
    }
    test("reset discards partial data and restarts sequence") {
        val (e,d) = greeted(); d.accept(e.frames(ByteArray(100), false, 23).first())
        e.reset(); d.reset(); check(!d.partial)
        val f = e.frames(byteArrayOf(42), true, 23).single()
        check(FrameCodec.firstHello(f)); check(d.accept(f)!!.data.contentEquals(byteArrayOf(42)))
    }
    test("malformed traffic does not bypass greeting phase") {
        val e = FrameCodec.Encoder(); val d = FrameCodec.Decoder()
        val hello = e.frames(ByteArray(22), true, 23)
        d.accept(hello.first()); reject { d.accept(e.frames(byteArrayOf(4), false, 23).first()) }
    }
    println("$passed protocol tests passed")
    architectureTests()
    reliabilityTests()
    securityTests()
}
