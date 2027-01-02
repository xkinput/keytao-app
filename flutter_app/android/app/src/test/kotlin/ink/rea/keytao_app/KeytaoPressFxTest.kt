package ink.rea.keytao_app

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoPressFxTest {
    private fun assertArgbClose(expected: Int, actual: Int, channelTolerance: Int = 1, label: String = "") {
        val ea = expected ushr 24
        val er = (expected shr 16) and 0xff
        val eg = (expected shr 8) and 0xff
        val eb = expected and 0xff
        val aa = actual ushr 24
        val ar = (actual shr 16) and 0xff
        val ag = (actual shr 8) and 0xff
        val ab = actual and 0xff
        val msg = "$label expected=0x${expected.toUInt().toString(16).padStart(8, '0')} " +
            "actual=0x${actual.toUInt().toString(16).padStart(8, '0')}"
        assertTrue(msg, kotlin.math.abs(ea - aa) <= channelTolerance)
        assertTrue(msg, kotlin.math.abs(er - ar) <= channelTolerance)
        assertTrue(msg, kotlin.math.abs(eg - ag) <= channelTolerance)
        assertTrue(msg, kotlin.math.abs(eb - ab) <= channelTolerance)
    }

    @Test
    fun `known values parse and unknown or wrong-case values fail closed`() {
        val expectedBodies = mapOf(
            "none" to KeytaoPressBody.NONE,
            "sink" to KeytaoPressBody.SINK,
            "scale" to KeytaoPressBody.SCALE,
            "bounce" to KeytaoPressBody.BOUNCE,
            "jelly" to KeytaoPressBody.JELLY,
            "lift" to KeytaoPressBody.LIFT,
            "glow" to KeytaoPressBody.GLOW,
            "flash" to KeytaoPressBody.FLASH,
            "ripple" to KeytaoPressBody.RIPPLE,
            "outline" to KeytaoPressBody.OUTLINE,
            "labelPop" to KeytaoPressBody.LABEL_POP,
            "colorCycle" to KeytaoPressBody.COLOR_CYCLE,
            "shine" to KeytaoPressBody.SHINE,
            "swing" to KeytaoPressBody.SWING,
        )
        assertEquals(14, expectedBodies.size)
        for ((name, body) in expectedBodies) {
            assertEquals(body, KeytaoPressBody.parse(name))
        }
        assertEquals(KeytaoPressBody.SINK, KeytaoPressBody.parse("Shine"))
        assertEquals(KeytaoPressBody.SINK, KeytaoPressBody.parse("Swing"))
        assertEquals(KeytaoPressBody.SINK, KeytaoPressBody.parse("firework"))

        val expectedOverlays = listOf(
            "ring", "sparkle", "confetti", "stars", "bubble", "wave", "ink", "charFly",
            "firework", "snow", "petals", "hearts", "coins", "lanterns", "bolt", "pixels",
        )
        assertEquals(16, expectedOverlays.size)
        for (name in expectedOverlays) {
            assertEquals(name, parsePressOverlayName(name))
            assertNotNull("Expected overlay enum for $name", KeytaoPressOverlay.parse(name))
        }
        assertEquals("none", parsePressOverlayName("none"))
        assertNull(KeytaoPressOverlay.parse("none"))
        assertEquals("none", parsePressOverlayName("Firework"))
        assertEquals("none", parsePressOverlayName("shine"))
        assertNull(KeytaoPressOverlay.parse("Pixels"))

        val expectedNeighbors = listOf("avoid", "shrink", "domino", "shake", "lightWave", "rainbowWave")
        assertEquals(6, expectedNeighbors.size)
        for (name in expectedNeighbors) {
            assertEquals(name, parsePressNeighborsName(name))
        }
        assertEquals("none", parsePressNeighborsName("none"))
        assertEquals("none", parsePressNeighborsName("LightWave"))
        assertEquals("none", parsePressNeighborsName("rainbowwave"))
        assertEquals("none", parsePressNeighborsName("wave"))

        val clampedLow = parseKeyPressFxConfig(JSONObject("""{"pressDuration": -10}"""), hasPressFx = true)
        val clampedHigh = parseKeyPressFxConfig(JSONObject("""{"pressDuration": 450}"""), hasPressFx = true)
        val missingDur = parseKeyPressFxConfig(JSONObject("""{"pressEffect": "shine"}"""), hasPressFx = true)
        assertEquals(0f, clampedLow.pressDuration, 0.001f)
        assertEquals(200f, clampedHigh.pressDuration, 0.001f)
        assertEquals(80f, missingDur.pressDuration, 0.001f)
        assertEquals(KeytaoPressBody.SHINE, missingDur.pressEffect)
    }

    @Test
    fun `caps enforce 8 body slots, 6 overlay groups and 72 primitives, and 2 light waves`() {
        val slots = KeytaoPressSlots()
        slots.clear(12)
        for (key in 0 until 8) {
            val slot = slots.acquire(key, now = 100L + key, body = KeytaoPressBody.SWING)
            assertNotNull("key $key should acquire slot", slot)
            slot!!.duration = 120f
        }
        assertEquals(8, slots.activeCount)
        assertNull("9th held key must not evict held slots", slots.acquire(8, now = 110L, body = KeytaoPressBody.SHINE))
        slots.hold(2, legacy = false)
        slots.hold(5, legacy = false)
        slots.release(2, now = 111L)
        slots.release(5, now = 112L)
        val recycled = slots.acquire(8, now = 113L, body = KeytaoPressBody.SHINE)
        assertNotNull("released slot should be recycled", recycled)
        assertNull("oldest released key 2 should be evicted", slots.slotFor(2))
        assertNotNull("newer released key 5 should remain", slots.slotFor(5))

        val bursts = KeytaoPressBursts()
        for (i in 0 until 6) {
            bursts.acquire(KeytaoPressOverlay.FIREWORK, now = 1000L + i * 10L, duration = 180f, seed = i + 1)
        }
        assertEquals(6, bursts.count)
        assertEquals(72, bursts.primitiveCount)
        bursts.acquire(KeytaoPressOverlay.PIXELS, now = 1070L, duration = 140f, seed = 7)
        assertEquals(6, bursts.count)
        assertEquals(72, bursts.primitiveCount)
        assertEquals(1010L, bursts[0].started)
        assertEquals(KeytaoPressOverlay.PIXELS, bursts[5].overlay)

        val lights = KeytaoPressLights()
        lights.acquire(false, 0xFFFFD36B.toInt(), 10f, 10f, 200f, started = 2000L, pressDuration = 180f, seed = 1, capacity = 4)
        lights.acquire(true, 0xFFFFD36B.toInt(), 20f, 20f, 200f, started = 2050L, pressDuration = 180f, seed = 2, capacity = 4)
        assertEquals(2, lights.count)
        lights.acquire(false, 0xFF7DF9FF.toInt(), 30f, 30f, 200f, started = 2100L, pressDuration = 180f, seed = 3, capacity = 4)
        assertEquals(2, lights.count)
        assertEquals(2050L, lights[0].started)
        assertEquals(2100L, lights[1].started)
    }

    @Test
    fun `shine matches Dart reference geometry and density scaling`() {
        val slots = KeytaoPressSlots()
        slots.clear(2)
        val slot = slots.acquire(0, now = 0L, body = KeytaoPressBody.SHINE)!!
        slot.duration = 120f
        slot.color = 0xFFFFD36B.toInt()
        assertEquals(312f, slot.runDuration(), 0.001f)
        assertEquals(0f, slot.releaseDuration(), 0.001f)
        assertFalse(slot.swapFill)
        assertFalse(slot.swapForeground)
        assertFalse(slot.drawOnTop)

        assertTrue(slots.advance(100L))
        val out = ShineSample()
        sampleShine(widthPx = 40f, heightPx = 50f, t = slot.run, color = slot.color!!, density = 1f, out = out)
        assertEquals(18f, out.band, 0.001f)
        assertEquals(46.92635f, out.x, 0.01f)
        assertArgbClose(0xBFFFD36B.toInt(), out.peakColor, 0, "shine peak")

        sampleShine(widthPx = 20f, heightPx = 50f, t = slot.run, color = slot.color!!, density = 1f, out = out)
        assertEquals(14f, out.band, 0.001f)

        // Density 2.5x scales logical coordinates proportionally.
        sampleShine(widthPx = 100f, heightPx = 125f, t = slot.run, color = slot.color!!, density = 2.5f, out = out)
        assertEquals(45f, out.band, 0.001f)
        assertEquals(46.92635f * 2.5f, out.x, 0.03f)
    }

    @Test
    fun `swing matches Dart reference keyframes`() {
        val slots = KeytaoPressSlots()
        slots.clear(1)
        val slot = slots.acquire(0, now = 0L, body = KeytaoPressBody.SWING)!!
        slot.duration = 120f
        assertEquals(360f, slot.runDuration(), 0.001f)
        assertEquals(0f, slot.releaseDuration(), 0.001f)
        assertFalse(slot.swapFill)
        assertFalse(slot.swapForeground)

        val expected = listOf(
            0L to 0f,
            36L to -3f,
            72L to -6f,
            144L to 5f,
            216L to -3f,
            288L to 1.5f,
        )
        for ((age, deg) in expected) {
            assertTrue("swing should animate at $age", slots.advance(age))
            assertTrue("swing should draw on top at $age", slot.drawOnTop)
            assertEquals("swing angle at $age", deg, slot.turn, 0.001f)
        }
        // Held past runDuration stops animating and hides effect.
        assertFalse(slots.advance(360L))
        assertFalse(slot.visible)
        assertFalse(slot.drawOnTop)
    }

    @Test
    fun `firework matches Dart reference launch and burst geometry`() {
        val bursts = KeytaoPressBursts()
        val burst = bursts.acquire(KeytaoPressOverlay.FIREWORK, now = 0L, duration = 180f, seed = 3)
        assertEquals(900f, burst.lifetime, 0.001f)
        val color = 0xFFFFD36B.toInt()
        val line = LineSample()

        // Phase 1: launch at age=100 (t=100/900)
        sampleFireworkLaunch(150f, 120f, 100f / 900f, color, density = 1f, out = line)
        assertEquals(150f, line.startX, 0.001f)
        assertEquals(73.60439f, line.startY, 0.01f)
        assertEquals(150f, line.endX, 0.001f)
        assertEquals(69.65643f, line.endY, 0.01f)
        assertEquals(2.4f, line.strokeWidth, 0.001f)
        assertArgbClose(0xFFFFE5A6.toInt(), line.color, 1, "firework launch")

        // Phase 2: burst at age=450 (t=0.5)
        val expectedRays = listOf(
            arrayOf<Any>(0, 165.51673f, 70.96911f, 186.22202f, 75.91550f, 0xE4FFD36B.toInt()),
            arrayOf<Any>(1, 160.67126f, 74.96299f, 174.91083f, 85.23875f, 0xE4FFE9B5.toInt()),
            arrayOf<Any>(2, 153.60847f, 84.60868f, 158.42357f, 107.75551f, 0xE4C9FF7A.toInt()),
            arrayOf<Any>(5, 137.39237f, 72.55700f, 120.56895f, 79.62226f, 0xE4C9FF7A.toInt()),
        )
        for (row in expectedRays) {
            val i = row[0] as Int
            sampleFireworkRay(150f, 120f, 0.5f, color, seed = 3, index = i, density = 1f, out = line)
            assertEquals("ray $i startX", row[1] as Float, line.startX, 0.02f)
            assertEquals("ray $i startY", row[2] as Float, line.startY, 0.02f)
            assertEquals("ray $i endX", row[3] as Float, line.endX, 0.02f)
            assertEquals("ray $i endY", row[4] as Float, line.endY, 0.02f)
            assertEquals("ray $i sw", 2.21622f, line.strokeWidth, 0.002f)
            assertArgbClose(row[5] as Int, line.color, 1, "firework ray $i")
        }
    }

    @Test
    fun `snow matches Dart reference positions, sizes, rotations and fade`() {
        val color = 0xFFEAF5FF.toInt()
        val stamp = StampSample()
        val t = 360f / 900f

        val expected = listOf(
            arrayOf<Any>(0, 104.91693f, 130.69538f, 9.06f, 162.91073f, 0.16556f, 0xF5EAF5FF.toInt()),
            arrayOf<Any>(1, 105.88761f, 108.96462f, 6.26f, 78.64421f, 0.23962f, 0xFFEAF5FF.toInt()),
            arrayOf<Any>(2, 134.58671f, 98.91385f, 10.81f, 174.37768f, 0.13876f, 0xC4EAF5FF.toInt()),
            arrayOf<Any>(3, 134.53323f, 119.93846f, 7.03f, 46.02189f, 0.21337f, 0xFFEAF5FF.toInt()),
            arrayOf<Any>(5, 172.53586f, 91.09692f, 6.26f, 70.08884f, 0.23962f, 0x62EAF5FF.toInt()),
        )
        for (row in expected) {
            val i = row[0] as Int
            assertTrue(sampleSnowFlake(150f, 120f, t, color, seed = 3, index = i, density = 1f, out = stamp))
            assertEquals("snow $i x", row[1] as Float, stamp.x, 0.02f)
            assertEquals("snow $i y", row[2] as Float, stamp.y, 0.02f)
            assertEquals("snow $i size", row[3] as Float, stamp.scaleX, 0.01f)
            assertEquals("snow $i rot", row[4] as Float, stamp.rotationDeg, 0.02f)
            assertEquals("snow $i stroke", row[5] as Float, stamp.strokeWidth, 0.001f)
            assertArgbClose(row[6] as Int, stamp.color, 1, "snow $i")
        }
        // Very early t=0.02 skips delayed flake i=1 (start=0.15).
        assertFalse(sampleSnowFlake(150f, 120f, 0.02f, color, seed = 3, index = 1, density = 1f, out = stamp))
    }

    @Test
    fun `petals match Dart reference drift, flip, rotation and fade`() {
        val color = 0xFFFFC4D0.toInt()
        val stamp = StampSample()
        val expected = listOf(
            // age=450 (t=0.5)
            arrayOf<Any>(0.5f, 0, 194.97054f, 148.59759f, 3.87f, 12.9f, 315.68451f, 0xFFFFC4D0.toInt()),
            arrayOf<Any>(0.5f, 1, 178.14246f, 149.22683f, 5.84051f, 10.9f, 178.88451f, 0xFFFFD9E0.toInt()),
            arrayOf<Any>(0.5f, 2, 142.21870f, 167.84474f, -13.70545f, 14.15f, 402.08451f, 0xFFFFCDD7.toInt()),
            // age=720 (t=0.8)
            arrayOf<Any>(0.8f, 0, 202.77054f, 163.78189f, -12.26863f, 12.9f, 360.37522f, 0x7FFFC4D0.toInt()),
            arrayOf<Any>(0.8f, 1, 185.94246f, 173.18447f, 5.25112f, 10.9f, 223.57522f, 0x7FFFD9E0.toInt()),
            arrayOf<Any>(0.8f, 2, 150.01870f, 179.76710f, 4.245f, 14.15f, 446.77522f, 0x7FFFCDD7.toInt()),
        )
        for (row in expected) {
            val t = row[0] as Float
            val i = row[1] as Int
            samplePetal(150f, 120f, t, color, seed = 3, index = i, density = 1f, out = stamp)
            assertEquals("petal t=$t i=$i x", row[2] as Float, stamp.x, 0.02f)
            assertEquals("petal t=$t i=$i y", row[3] as Float, stamp.y, 0.02f)
            assertEquals("petal t=$t i=$i sx", row[4] as Float, stamp.scaleX, 0.02f)
            assertEquals("petal t=$t i=$i sy", row[5] as Float, stamp.scaleY, 0.01f)
            assertEquals("petal t=$t i=$i rot", row[6] as Float, stamp.rotationDeg, 0.02f)
            assertArgbClose(row[7] as Int, stamp.color, 1, "petal t=$t i=$i")
        }
    }

    @Test
    fun `hearts match Dart reference stagger, pop scale and rise`() {
        val color = 0xFFFF5599.toInt()
        val stamp = StampSample()
        val expected = listOf(
            arrayOf<Any>(0, 119.96057f, 60.78316f, 15.64f, 7.79223f, 0xE3FF5599.toInt()),
            arrayOf<Any>(1, 124.15708f, 72.94897f, 12.44f, -9.62569f, 0xFFFF88B8.toInt()),
            arrayOf<Any>(4, 166.08856f, 79.35753f, 17.03205f, 3.66693f, 0xFFFF5599.toInt()),
            arrayOf<Any>(5, 186.24345f, 96.03086f, 11.89002f, -6.41713f, 0xFFFF88B8.toInt()),
        )
        for (row in expected) {
            val i = row[0] as Int
            assertTrue(sampleHeart(150f, 120f, age = 240L, lifetime = 600f, color = color, seed = 3, index = i, density = 1f, out = stamp))
            assertEquals("heart $i x", row[1] as Float, stamp.x, 0.02f)
            assertEquals("heart $i y", row[2] as Float, stamp.y, 0.02f)
            assertEquals("heart $i size", row[3] as Float, stamp.scaleX, 0.02f)
            assertEquals("heart $i rot", row[4] as Float, stamp.rotationDeg, 0.02f)
            assertArgbClose(row[5] as Int, stamp.color, 1, "heart $i")
        }
        // Before stagger starts (age=100, i=4 -> age-160 < 0) is skipped.
        assertFalse(sampleHeart(150f, 120f, age = 100L, lifetime = 600f, color = color, seed = 3, index = 4, density = 1f, out = stamp))
    }

    @Test
    fun `coins match Dart reference arc, flip glint and fade`() {
        val color = 0xFFF7C860.toInt()
        val stamp = StampSample()
        val expected = listOf(
            // age=360 (t=0.4)
            arrayOf<Any>(0.4f, 0, 90.40240f, 69.9f, 7.32568f, 19.9f, 6.81820f, 0xFFF7C860.toInt()),
            arrayOf<Any>(0.4f, 2, 155.55161f, 62.7f, 20.11485f, 21.15f, 16.44389f, 0xFFF7C860.toInt()),
            arrayOf<Any>(0.4f, 4, 212.98273f, 72.6f, 3.72889f, 19.9f, 3.20856f, 0xFFF9D688.toInt()),
            // age=720 (t=0.8)
            arrayOf<Any>(0.8f, 0, 88.38f, 120.0f, 18.92602f, 19.9f, 6.81820f, 0x92F9D688.toInt()),
            arrayOf<Any>(0.8f, 2, 155.74f, 120.0f, 7.78583f, 21.15f, 16.44389f, 0x92F9D688.toInt()),
            arrayOf<Any>(0.8f, 4, 215.12f, 120.0f, 12.68474f, 19.9f, 3.20856f, 0x92F9D688.toInt()),
        )
        for (row in expected) {
            val t = row[0] as Float
            val i = row[1] as Int
            sampleCoin(150f, 120f, t, color, seed = 3, index = i, density = 1f, out = stamp)
            assertEquals("coin t=$t i=$i x", row[2] as Float, stamp.x, 0.02f)
            assertEquals("coin t=$t i=$i y", row[3] as Float, stamp.y, 0.02f)
            assertEquals("coin t=$t i=$i sx", row[4] as Float, stamp.scaleX, 0.02f)
            assertEquals("coin t=$t i=$i sy", row[5] as Float, stamp.scaleY, 0.01f)
            assertEquals("coin t=$t i=$i rot", row[6] as Float, stamp.rotationDeg, 0.02f)
            assertArgbClose(row[7] as Int, stamp.color, 1, "coin t=$t i=$i")
        }
    }

    @Test
    fun `lanterns match Dart reference rise, sway and three color layers`() {
        val color = 0xFFD93829.toInt()
        val out = LanternSample()
        val expected = listOf(
            // age=60 (t=0.1)
            arrayOf<Any>(0.1f, 0, 108.02366f, 95.36758f, 23.06f, -6.82128f, 0x14E19A54.toInt(), 0xAAD93829.toInt(), 0x80F0D3A9.toInt()),
            arrayOf<Any>(0.1f, 1, 151.91227f, 100.24491f, 20.26f, 4.38260f, 0x14E19A54.toInt(), 0xAAD93829.toInt(), 0x80F0D3A9.toInt()),
            // age=240 (t=0.4)
            arrayOf<Any>(0.4f, 0, 112.27734f, 68.82197f, 23.06f, 2.92744f, 0x1FE19A54.toInt(), 0xFFD93829.toInt(), 0xBFF0D3A9.toInt()),
            arrayOf<Any>(0.4f, 2, 191.78933f, 61.77828f, 24.81f, 6.39267f, 0x1FE19A54.toInt(), 0xFFD93829.toInt(), 0xBFF0D3A9.toInt()),
            // age=480 (t=0.8)
            arrayOf<Any>(0.8f, 1, 151.60748f, 76.77796f, 20.26f, 3.68407f, 0x0FE19A54.toInt(), 0x7FD93829.toInt(), 0x60F0D3A9.toInt()),
        )
        for (row in expected) {
            val t = row[0] as Float
            val i = row[1] as Int
            sampleLantern(150f, 120f, t, color, seed = 3, index = i, density = 1f, out = out)
            assertEquals("lantern t=$t i=$i x", row[2] as Float, out.x, 0.02f)
            assertEquals("lantern t=$t i=$i y", row[3] as Float, out.y, 0.02f)
            assertEquals("lantern t=$t i=$i size", row[4] as Float, out.size, 0.01f)
            assertEquals("lantern t=$t i=$i sway", row[5] as Float, out.swayDeg, 0.02f)
            assertArgbClose(row[6] as Int, out.haloColor, 1, "lantern halo t=$t i=$i")
            assertArgbClose(row[7] as Int, out.bodyColor, 1, "lantern body t=$t i=$i")
            assertArgbClose(row[8] as Int, out.coreColor, 1, "lantern core t=$t i=$i")
        }
    }

    @Test
    fun `bolt matches Dart reference step flicker and 5-segment zigzag path`() {
        val bursts = KeytaoPressBursts()
        val burst = bursts.acquire(KeytaoPressOverlay.BOLT, now = 0L, duration = 120f, seed = 3)
        assertEquals(240f, burst.lifetime, 0.001f)

        val color = 0xFF7DF9FF.toInt()
        val out = BoltSample()
        sampleBolt(150f, 120f, age = 120L, color = color, seed = 3, index = 0, density = 1f, out = out)
        assertEquals(2, out.step)
        assertEquals(0.95f, out.flicker, 0.001f)
        assertEquals(35.3f, out.reach, 0.01f)
        assertEquals(6f, out.glowWidth, 0.001f)
        assertEquals(2f, out.coreWidth, 0.001f)
        assertArgbClose(0x4E7DF9FF.toInt(), out.glowColor, 1, "bolt glow")
        assertArgbClose(0xF2D2FDFF.toInt(), out.coreColor, 1, "bolt core")
        val pts0 = listOf(
            151.02996f to 127.72482f,
            163.07341f to 128.39349f,
            157.08100f to 140.61741f,
            171.49893f to 139.76480f,
            169.04296f to 149.72298f,
        )
        for (k in 0 until 5) {
            assertEquals("bolt 0 pt $k x", pts0[k].first, out.xs[k], 0.02f)
            assertEquals("bolt 0 pt $k y", pts0[k].second, out.ys[k], 0.02f)
        }

        sampleBolt(150f, 120f, age = 120L, color = color, seed = 3, index = 3, density = 1f, out = out)
        assertEquals(37.12f, out.reach, 0.01f)
        val pts3 = listOf(
            159.72789f to 116.02037f,
            151.96308f to 104.72729f,
            166.72843f to 102.85375f,
            158.02255f to 91.16722f,
            164.31833f to 85.75267f,
        )
        for (k in 0 until 5) {
            assertEquals("bolt 3 pt $k x", pts3[k].first, out.xs[k], 0.02f)
            assertEquals("bolt 3 pt $k y", pts3[k].second, out.ys[k], 0.02f)
        }
    }

    @Test
    fun `pixels match Dart reference 4dp grid snap, hue rotation and stepped alpha`() {
        val bursts = KeytaoPressBursts()
        val burst = bursts.acquire(KeytaoPressOverlay.PIXELS, now = 0L, duration = 140f, seed = 3)
        assertEquals(420f, burst.lifetime, 0.001f)

        val color = 0xFF7DF9FF.toInt()
        val out = PixelSample()
        val expected = listOf(
            arrayOf<Any>(0, 188.0f, 136.0f, 8.0f, 0x807DF9FF.toInt()),
            arrayOf<Any>(1, 173.5f, 141.5f, 5.0f, 0x80837DFF.toInt()),
            arrayOf<Any>(2, 148.0f, 168.0f, 8.0f, 0x80FF837D.toInt()),
            arrayOf<Any>(3, 145.5f, 149.5f, 5.0f, 0x807DFF83.toInt()),
        )
        for (row in expected) {
            val i = row[0] as Int
            samplePixel(150f, 120f, t = 0.5f, color = color, seed = 3, index = i, density = 1f, out = out)
            assertEquals("pixel $i left", row[1] as Float, out.left, 0.001f)
            assertEquals("pixel $i top", row[2] as Float, out.top, 0.001f)
            assertEquals("pixel $i size", row[3] as Float, out.size, 0.001f)
            assertArgbClose(row[4] as Int, out.color, 1, "pixel $i")
        }
    }

    @Test
    fun `lightWave and rainbowWave match Dart reference wave envelope and hue`() {
        val lights = KeytaoPressLights()
        val baseColor = 0xFFFFD36B.toInt()
        val lw = lights.acquire(
            rainbow = false, color = baseColor,
            originX = 150f, originY = 120f, reach = 300f,
            started = 0L, pressDuration = 180f, seed = 15, capacity = 3,
        )
        assertEquals(900f, lw.duration, 0.001f)
        // Centers at (150, 120) d=0.0, (240, 120) d=0.3, (390, 120) d=0.8
        lw.addKey(130f, 100f, 170f, 140f, 12f)
        lw.addKey(220f, 100f, 260f, 140f, 12f)
        lw.addKey(370f, 100f, 410f, 140f, 12f)

        val sample = LightKeySample()
        assertTrue(sampleLightKey(lw, 0, now = 270L, out = sample))
        assertEquals(0.0f, sample.distanceRatio, 0.001f)
        assertEquals(0.75f, sample.waveProgress, 0.001f)
        assertEquals(0.70711f, sample.amount, 0.001f)
        assertArgbClose(0x3DFFD36B.toInt(), sample.fillColor, 1, "lightWave key A fill")
        assertArgbClose(0xB4FFD36B.toInt(), sample.edgeColor, 1, "lightWave key A edge")

        assertTrue(sampleLightKey(lw, 1, now = 270L, out = sample))
        assertEquals(0.3f, sample.distanceRatio, 0.001f)
        assertEquals(0.3f, sample.waveProgress, 0.001f)
        assertEquals(0.69980f, sample.amount, 0.001f)
        assertArgbClose(0x3DFFD36B.toInt(), sample.fillColor, 1, "lightWave key B fill")
        assertArgbClose(0xB2FFD36B.toInt(), sample.edgeColor, 1, "lightWave key B edge")

        assertFalse("key C wave front has not arrived yet", sampleLightKey(lw, 2, now = 270L, out = sample))

        // Rainbow wave uses seed=15 (>12) without modulo-12 wrap.
        val rb = lights.acquire(
            rainbow = true, color = baseColor,
            originX = 150f, originY = 120f, reach = 300f,
            started = 0L, pressDuration = 180f, seed = 15, capacity = 3,
        )
        rb.addKey(130f, 100f, 170f, 140f, 12f)
        rb.addKey(220f, 100f, 260f, 140f, 12f)
        rb.addKey(370f, 100f, 410f, 140f, 12f)

        assertTrue(sampleLightKey(rb, 0, now = 270L, out = sample))
        assertArgbClose(0x3DFF386A.toInt(), sample.fillColor, 1, "rainbowWave key A fill")
        assertArgbClose(0xB4FF386A.toInt(), sample.edgeColor, 1, "rainbowWave key A edge")

        assertTrue(sampleLightKey(rb, 1, now = 270L, out = sample))
        assertArgbClose(0x3DAFFF38.toInt(), sample.fillColor, 1, "rainbowWave key B fill")
        assertArgbClose(0xB2AFFF38.toInt(), sample.edgeColor, 1, "rainbowWave key B edge")
    }

    @Test
    fun `no more frames are requested after the last effect ends`() {
        val slots = KeytaoPressSlots()
        val bursts = KeytaoPressBursts()
        val lights = KeytaoPressLights()
        val neighbors = KeytaoPressNeighbors()
        slots.clear(4)

        // Start a shine body (312 ms), swing body (360 ms), firework burst (900 ms) and lightWave (900 ms).
        slots.hold(0, legacy = false)
        slots.acquire(0, now = 100L, body = KeytaoPressBody.SHINE)!!.apply {
            duration = 120f
            color = 0xFFFFD36B.toInt()
        }
        slots.hold(1, legacy = false)
        slots.acquire(1, now = 100L, body = KeytaoPressBody.SWING)!!.apply {
            duration = 120f
        }
        bursts.acquire(KeytaoPressOverlay.FIREWORK, now = 100L, duration = 180f, seed = 1)
        lights.acquire(true, 0xFFFFD36B.toInt(), 100f, 100f, 300f, started = 100L, pressDuration = 180f, seed = 1, capacity = 2)

        // Release both keys early; effects keep running until their lifetimes finish.
        slots.release(0, now = 150L)
        slots.release(1, now = 150L)

        assertTrue(advancePressFxFrame(slots, bursts, lights, neighbors, now = 400L))
        assertEquals(2, slots.activeCount)
        assertEquals(1, bursts.count)
        assertEquals(1, lights.count)

        // After shine (412) and swing (460) finish, burst + lightWave still run until 1000.
        assertTrue(advancePressFxFrame(slots, bursts, lights, neighbors, now = 500L))
        assertEquals(0, slots.activeCount)
        assertEquals(1, bursts.count)
        assertEquals(1, lights.count)

        assertTrue(advancePressFxFrame(slots, bursts, lights, neighbors, now = 999L))
        assertFalse(
            "no more frames may be requested once the last effect expires",
            advancePressFxFrame(slots, bursts, lights, neighbors, now = 1000L),
        )
        assertEquals(0, slots.activeCount)
        assertEquals(0, bursts.count)
        assertEquals(0, lights.count)
        assertFalse(neighbors.active)

        // Verify a standalone lightWave stops redrawing at its exact expiry.
        lights.acquire(false, 0xFFFFD36B.toInt(), 0f, 0f, 200f, started = 2000L, pressDuration = 80f, seed = 2, capacity = 1)
        assertTrue(advancePressFxFrame(slots, bursts, lights, neighbors, now = 2399L))
        assertFalse(advancePressFxFrame(slots, bursts, lights, neighbors, now = 2400L))
        assertEquals(0, lights.count)
    }

    @Test
    fun `market theme files resolve through KeytaoTheme into drawn effects end to end`() {
        val stream = requireNotNull(javaClass.classLoader?.getResourceAsStream("market_themes_press_fx.json")) {
            "market_themes_press_fx.json test resource missing"
        }
        val themes = JSONObject(stream.bufferedReader().use { it.readText() })

        // 1. midnight-fireworks (dark): glow + firework on character keys, + lightWave on enter.
        val fireworksKb = themes.getJSONObject("rea.midnight-fireworks")
            .getJSONObject("dark").getJSONObject("mobile").getJSONObject("keyboard")
        assertTrue(fireworksKb.hasPressFx())
        val fwChar = resolveKeyPressFxFromKeyboardJson(fireworksKb, type = "character")
        assertEquals(KeytaoPressBody.GLOW, fwChar.pressEffect)
        assertEquals("firework", fwChar.pressOverlay)
        assertEquals("none", fwChar.pressNeighbors)
        assertEquals(180f, fwChar.pressDuration, 0.001f)
        assertEquals(0xFFFFD36B.toInt(), fwChar.pressEffectColor?.toArgb())

        val fwEnter = resolveKeyPressFxFromKeyboardJson(fireworksKb, type = "enter")
        assertEquals(KeytaoPressBody.GLOW, fwEnter.pressEffect)
        assertEquals("firework", fwEnter.pressOverlay)
        assertEquals("lightWave", fwEnter.pressNeighbors)
        assertEquals(180f, fwEnter.pressDuration, 0.001f)
        assertEquals(0xFFFFD36B.toInt(), fwEnter.pressEffectColor?.toArgb())

        val slots = KeytaoPressSlots().apply { clear(3) }
        val bursts = KeytaoPressBursts()
        val lights = KeytaoPressLights()
        val neighbors = KeytaoPressNeighbors()

        val fwOverlay = requireNotNull(KeytaoPressOverlay.parse(fwEnter.pressOverlay))
        val fwBurst = bursts.acquire(fwOverlay, now = 0L, duration = fwEnter.pressDuration, seed = 3)
        val fwLight = lights.acquire(
            rainbow = fwEnter.pressNeighbors == "rainbowWave",
            color = fwEnter.pressEffectColor!!.toArgb(),
            originX = 150f, originY = 120f, reach = 300f,
            started = 0L, pressDuration = fwEnter.pressDuration, seed = 15, capacity = 2,
        )
        fwLight.addKey(130f, 100f, 170f, 140f, 12f)
        fwLight.addKey(220f, 100f, 260f, 140f, 12f)

        val ray = LineSample()
        sampleFireworkRay(150f, 120f, 450f / fwBurst.lifetime, fwEnter.pressEffectColor!!.toArgb(), seed = 3, index = 0, density = 1f, out = ray)
        assertEquals(186.22202f, ray.endX, 0.02f)
        assertArgbClose(0xE4FFD36B.toInt(), ray.color, 1, "midnight-fireworks ray 0")

        val lightOut = LightKeySample()
        assertTrue(sampleLightKey(fwLight, 1, now = 270L, out = lightOut))
        assertArgbClose(0xB2FFD36B.toInt(), lightOut.edgeColor, 1, "midnight-fireworks lightWave edge")
        assertFalse(advancePressFxFrame(slots, bursts, lights, neighbors, now = 900L))

        // 2. arcade (dark): sink + pixels on character keys, + shake on enter.
        val arcadeKb = themes.getJSONObject("rea.arcade")
            .getJSONObject("dark").getJSONObject("mobile").getJSONObject("keyboard")
        assertTrue(arcadeKb.hasPressFx())
        val arcadeChar = resolveKeyPressFxFromKeyboardJson(arcadeKb, type = "character")
        assertEquals(KeytaoPressBody.SINK, arcadeChar.pressEffect)
        assertEquals("pixels", arcadeChar.pressOverlay)
        assertEquals("none", arcadeChar.pressNeighbors)
        assertEquals(140f, arcadeChar.pressDuration, 0.001f)
        assertEquals(0xFF7DF9FF.toInt(), arcadeChar.pressEffectColor?.toArgb())

        val arcadeEnter = resolveKeyPressFxFromKeyboardJson(arcadeKb, type = "enter")
        assertEquals("pixels", arcadeEnter.pressOverlay)
        assertEquals("shake", arcadeEnter.pressNeighbors)

        val pxBurst = bursts.acquire(requireNotNull(KeytaoPressOverlay.parse(arcadeChar.pressOverlay)), now = 0L, duration = arcadeChar.pressDuration, seed = 3)
        val px = PixelSample()
        samplePixel(150f, 120f, 210f / pxBurst.lifetime, arcadeChar.pressEffectColor!!.toArgb(), seed = 3, index = 2, density = 1f, out = px)
        assertEquals(148.0f, px.left, 0.001f)
        assertEquals(168.0f, px.top, 0.001f)
        assertEquals(8.0f, px.size, 0.001f)
        assertArgbClose(0x80FF837D.toInt(), px.color, 1, "arcade pixel 2")
        assertFalse(advancePressFxFrame(slots, bursts, lights, neighbors, now = 420L))

        // 3. first-snow & red-packet (dark): snow + coins resolve and run cleanly.
        val snowKb = themes.getJSONObject("rea.first-snow")
            .getJSONObject("dark").getJSONObject("mobile").getJSONObject("keyboard")
        val snowChar = resolveKeyPressFxFromKeyboardJson(snowKb, type = "character")
        assertEquals(KeytaoPressBody.LIFT, snowChar.pressEffect)
        assertEquals("snow", snowChar.pressOverlay)
        assertEquals(180f, snowChar.pressDuration, 0.001f)

        val coinKb = themes.getJSONObject("rea.red-packet")
            .getJSONObject("dark").getJSONObject("mobile").getJSONObject("keyboard")
        val coinChar = resolveKeyPressFxFromKeyboardJson(coinKb, type = "character")
        assertEquals(KeytaoPressBody.SINK, coinChar.pressEffect)
        assertEquals("coins", coinChar.pressOverlay)
        assertEquals(180f, coinChar.pressDuration, 0.001f)
    }
}
