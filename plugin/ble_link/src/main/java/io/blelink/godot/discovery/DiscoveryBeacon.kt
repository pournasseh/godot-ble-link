package io.blelink.godot

/** The service UUID is already filtered by the scan. Metadata is never identity. */
internal data class DiscoveryBeacon(val token: Long, val info: ByteArray) {
    companion object {
        fun parse(manufacturer: ByteArray?, localName: String?): DiscoveryBeacon? {
            // If our manufacturer ID is present, reject malformed/wrong-version data
            // rather than falling through to a local-name interpretation.
            if (manufacturer != null) {
                if (manufacturer.size !in 5..(5 + FrameCodec.MAX_INFO) ||
                    manufacturer[0] != FrameCodec.VERSION) return null
                val token = (1..4).fold(0L) { v, i -> (v shl 8) or (manufacturer[i].toLong() and 255) }
                if (token == 0L) return null
                return DiscoveryBeacon(token, manufacturer.copyOfRange(5, manufacturer.size))
            }
            if (localName == null || !Regex("B2[0-9A-Z]{6}").matches(localName)) return null
            val token = localName.substring(2).toLong(36)
            if (token !in 1..Int.MAX_VALUE.toLong()) return null
            return DiscoveryBeacon(token, ByteArray(0))
        }
    }
}
