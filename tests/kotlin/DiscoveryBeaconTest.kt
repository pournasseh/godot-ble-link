package io.blelink.godot

fun testDiscoveryBeacon() {
    val android = DiscoveryBeacon.parse(byteArrayOf(2, 0, 0, 0, 42, 7), null)!!
    check(android.token == 42L && android.info.contentEquals(byteArrayOf(7)))
    val ios = DiscoveryBeacon.parse(null, "B2000016")!!
    check(ios.token == 42L && ios.info.isEmpty())
    check(DiscoveryBeacon.parse(null, "B200000") == null)
    check(DiscoveryBeacon.parse(null, "B2000000") == null)
    check(DiscoveryBeacon.parse(null, "B20000000") == null)
    check(DiscoveryBeacon.parse(null, "B2ZZZZZZ") == null)
    check(DiscoveryBeacon.parse(byteArrayOf(1, 0, 0, 0, 42), "B2000016") == null)
}
