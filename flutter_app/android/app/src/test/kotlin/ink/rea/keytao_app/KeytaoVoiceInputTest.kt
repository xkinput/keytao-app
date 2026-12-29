package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoVoiceInputTest {
    @Test
    fun `partial replaces partial and ignores empty updates`() {
        val voice = KeytaoVoiceInput()
        val editor = Any()
        val token = voice.start(editor)
        assertEquals("hello", voice.partial(token, editor, "hello"))
        assertEquals("hello world", voice.partial(token, editor, "hello world"))
        assertNull(voice.partial(token, editor, ""))
        assertEquals("hello world", voice.finish(token, editor, ""))
    }

    @Test
    fun `unstable text is appended to the first recognition result`() {
        val voice = KeytaoVoiceInput()
        val editor = Any()
        val token = voice.start(editor)
        assertEquals("hello world", voice.partial(token, editor, "hello", " world"))
        assertEquals("world", voice.partial(token, editor, null, "world"))
    }

    @Test
    fun `final replaces partial and commits exactly once`() {
        val voice = KeytaoVoiceInput()
        val editor = Any()
        val token = voice.start(editor)
        voice.partial(token, editor, "hello")
        voice.transcribe()
        assertEquals("hello world", voice.finish(token, editor, "hello world"))
        assertEquals(KeytaoVoiceInput.State.IDLE, voice.state)
        assertNull(voice.finish(token, editor, "duplicate"))
        assertNull(voice.partial(token, editor, "late partial"))
        assertFalse(voice.cancel(editor))
    }

    @Test
    fun `empty or missing final commits the last partial`() {
        for (finalText in listOf("", null)) {
            val voice = KeytaoVoiceInput()
            val editor = Any()
            val token = voice.start(editor)
            voice.partial(token, editor, "last partial")
            assertEquals("last partial", voice.finish(token, editor, finalText))
            assertFalse(voice.cancel(editor))
        }
    }

    @Test
    fun `recognizers without partials commit only a nonempty final`() {
        val voice = KeytaoVoiceInput()
        val editor = Any()
        assertEquals("final only", voice.finish(voice.start(editor), editor, "final only"))
        assertNull(voice.finish(voice.start(editor), editor, ""))
        assertNull(voice.finish(voice.start(editor), editor, null))
        assertFalse(voice.cancel(editor))
    }

    @Test
    fun `cancel clears composing exactly once and rejects later results`() {
        val voice = KeytaoVoiceInput()
        val editor = Any()
        val token = voice.start(editor)
        voice.partial(token, editor, "unfinished")
        assertTrue(voice.cancel(editor))
        assertFalse(voice.cancel(editor))
        assertNull(voice.partial(token, editor, "late partial"))
        assertNull(voice.finish(token, editor, "late final"))
    }

    @Test
    fun `stale token cannot replace or commit the new session partial`() {
        val voice = KeytaoVoiceInput()
        val editor = Any()
        val staleToken = voice.start(editor)
        voice.partial(staleToken, editor, "old")
        assertTrue(voice.cancel(editor))
        val token = voice.start(editor)
        voice.partial(token, editor, "current")
        assertNull(voice.partial(staleToken, editor, "stale"))
        assertNull(voice.finish(staleToken, editor, "stale final"))
        assertEquals("current", voice.finish(token, editor, ""))
    }

    @Test
    fun `changed editor never receives partial final or composing clear`() {
        val voice = KeytaoVoiceInput()
        val editor = Any()
        val nextEditor = Any()
        val token = voice.start(editor)
        voice.partial(token, editor, "old editor")
        assertNull(voice.partial(token, nextEditor, "new editor"))
        assertFalse(voice.cancel(nextEditor))
        assertNull(voice.finish(token, nextEditor, "late final"))
        val nextToken = voice.start(editor)
        voice.partial(nextToken, editor, "old editor")
        assertNull(voice.finish(nextToken, nextEditor, "wrong editor"))
        assertTrue(voice.cancel(editor))
    }

    @Test
    fun `permission is permanently denied only after rationale becomes unavailable`() {
        assertTrue(KeytaoVoiceInput.shouldMarkPermissionPermanentlyDenied(true, true, false))
        assertFalse(KeytaoVoiceInput.shouldMarkPermissionPermanentlyDenied(true, false, false))
        assertFalse(KeytaoVoiceInput.shouldMarkPermissionPermanentlyDenied(true, true, true))
        assertFalse(KeytaoVoiceInput.shouldMarkPermissionPermanentlyDenied(true, null, false))
        assertFalse(KeytaoVoiceInput.shouldMarkPermissionPermanentlyDenied(false, true, false))
    }

    @Test
    fun `voice is offered only when every condition holds`() {
        for (available in listOf(false, true)) {
            for (privacyAllowed in listOf(false, true)) {
                for (composing in listOf(false, true)) {
                    for (configured in listOf(false, true)) {
                        for (denied in listOf(false, true)) {
                            assertEquals(
                                available && privacyAllowed && !composing && !configured && !denied,
                                KeytaoVoiceInput.isOffered(available, privacyAllowed, composing, configured, denied),
                            )
                        }
                    }
                }
            }
        }
    }

    @Test
    fun `voice moves from recording through transcribing to idle`() {
        val voice = KeytaoVoiceInput()
        assertEquals(KeytaoVoiceInput.State.IDLE, voice.state)
        voice.transcribe()
        assertEquals(KeytaoVoiceInput.State.IDLE, voice.state)
        voice.start()
        assertEquals(KeytaoVoiceInput.State.RECORDING, voice.state)
        voice.transcribe()
        assertEquals(KeytaoVoiceInput.State.TRANSCRIBING, voice.state)
        voice.cancel()
        assertEquals(KeytaoVoiceInput.State.IDLE, voice.state)
    }

    @Test
    fun `current callbacks can finish while transcribing`() {
        val voice = KeytaoVoiceInput()
        val committed = mutableListOf<String>()
        val token = voice.start()
        voice.runIfCurrent(token) { voice.transcribe() }
        assertEquals(KeytaoVoiceInput.State.TRANSCRIBING, voice.state)
        voice.runIfCurrent(token) {
            voice.cancel()
            committed.add("final result")
        }
        assertEquals(KeytaoVoiceInput.State.IDLE, voice.state)
        voice.runIfCurrent(token) { committed.add("duplicate result") }
        assertEquals(listOf("final result"), committed)
    }

    @Test
    fun `late callbacks cannot commit after cancellation or a new session`() {
        val voice = KeytaoVoiceInput()
        val committed = mutableListOf<String>()
        val oldToken = voice.start()
        assertEquals(KeytaoVoiceInput.State.RECORDING, voice.state)
        voice.cancel()
        voice.runIfCurrent(oldToken) {
            voice.transcribe()
            committed.add("late result")
        }
        assertEquals(KeytaoVoiceInput.State.IDLE, voice.state)
        val token = voice.start()
        voice.runIfCurrent(oldToken) {
            voice.transcribe()
            committed.add("previous field")
        }
        assertEquals(KeytaoVoiceInput.State.RECORDING, voice.state)
        voice.runIfCurrent(token) {
            voice.cancel()
            committed.add("final result")
        }
        voice.runIfCurrent(token) { committed.add("duplicate result") }
        assertEquals(listOf("final result"), committed)
    }

    @Test
    fun `no suggestions text editors still allow voice input while password and incognito block it`() {
        val plain = InputPrivacyMode(password = false, noLearning = false, noSuggestions = false)
        val noSuggestions = InputPrivacyMode(password = false, noLearning = false, noSuggestions = true)
        val incognito = InputPrivacyMode(password = false, noLearning = true, noSuggestions = false)
        val password = InputPrivacyMode(password = true, noLearning = false, noSuggestions = false)

        assertTrue(plain.allowsVoiceInput)
        assertTrue(noSuggestions.allowsVoiceInput)
        assertFalse(noSuggestions.allowsLearning)
        assertFalse(incognito.allowsVoiceInput)
        assertFalse(password.allowsVoiceInput)
    }

    @Test
    fun `available system recognizer does not need to appear in the engine picker`() {
        val status = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = emptyList(),
            configuredComponent = "com.vendor.speech/.SystemRecognizer",
            permissionGranted = true,
            permissionPermanentlyDenied = false,
        )
        assertTrue(status.ready)
        assertTrue(status.usesSystemDefault)
        assertFalse(status.selectionInvalid)
        assertNull(status.selectedEngineName)
    }

    @Test
    fun `on device fallback ignores stale system selection and other engines`() {
        val otherEngine = VoiceEngineInfo("Other Voice", "org.example.voice", "org.example.voice/.Recognizer")
        val status = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(otherEngine),
            configuredComponent = "com.removed.pkg/.OldService",
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            usesOnDeviceRecognizer = true,
        )
        assertTrue(status.ready)
        assertTrue(status.usesSystemDefault)
        assertFalse(status.selectionInvalid)
        assertNull(status.selectedEngineComponent)
    }

    @Test
    fun `voice support status distinguishes missing engine, unselected engine, and ready engine`() {
        val google = VoiceEngineInfo(
            label = "Google Speech",
            packageName = "com.google.android.tts",
            component = "com.google.android.tts/com.google.android.apps.speech.tts.googletts.service.GoogleTTSRecognitionService",
            settingsActivity = "com.google.android.tts.VoiceSettingsActivity",
        )
        val futo = VoiceEngineInfo(
            label = "FUTO Voice",
            packageName = "org.futo.voiceinput",
            component = "org.futo.voiceinput/.RecognitionService",
            settingsActivity = null,
        )

        val missing = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = false,
            engines = emptyList(),
            configuredComponent = null,
            permissionGranted = false,
            permissionPermanentlyDenied = false,
        )
        assertFalse(missing.engineInstalled)
        assertFalse(missing.engineSelected)
        assertFalse(missing.ready)

        val stale = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = false,
            engines = listOf(google, futo),
            configuredComponent = "com.removed.pkg/.OldService",
            permissionGranted = true,
            permissionPermanentlyDenied = false,
        )
        assertTrue(stale.engineInstalled)
        assertFalse(stale.engineSelected)
        assertTrue(stale.selectionInvalid)
        assertFalse(stale.ready)

        val selectedShorthand = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(google, futo),
            configuredComponent = "org.futo.voiceinput/.RecognitionService",
            permissionGranted = true,
            permissionPermanentlyDenied = false,
        )
        assertTrue(selectedShorthand.engineInstalled)
        assertTrue(selectedShorthand.engineSelected)
        assertFalse(selectedShorthand.selectionInvalid)
        assertEquals("FUTO Voice", selectedShorthand.selectedEngineName)
        assertFalse(selectedShorthand.hasModelSettings)
        assertTrue(selectedShorthand.ready)

        val override = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(google, futo),
            configuredComponent = google.component,
            preferredComponent = futo.component,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
        )
        assertEquals(futo.component, override.preferredEngineComponent)
        assertEquals(futo.component, override.selectedEngineComponent)
        assertFalse(override.hasModelSettings)

        val removed = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = false,
            engines = listOf(google),
            configuredComponent = google.component,
            preferredComponent = futo.component,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
        )
        assertTrue(removed.selectionInvalid)
        assertFalse(removed.ready)
        assertFalse(removed.hasModelSettings)

        val systemDefaultSingle = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(google),
            configuredComponent = null,
            permissionGranted = false,
            permissionPermanentlyDenied = true,
        )
        assertTrue(systemDefaultSingle.engineInstalled)
        assertTrue(systemDefaultSingle.engineSelected)
        assertTrue(systemDefaultSingle.usesSystemDefault)
        assertEquals("Google Speech", systemDefaultSingle.selectedEngineName)
        assertNull(systemDefaultSingle.preferredEngineComponent)
        assertTrue(systemDefaultSingle.hasModelSettings)
        assertTrue(systemDefaultSingle.permissionPermanentlyDenied)
        assertFalse(systemDefaultSingle.ready)
    }

    @Test
    fun `voice support normalizes component and relative settings activity names`() {
        assertEquals(
            "org.example/org.example.MyService",
            KeytaoVoiceSupport.normalizeComponentName("org.example/.MyService"),
        )
        assertEquals(
            "org.example/org.example.MyService",
            KeytaoVoiceSupport.normalizeComponentName("org.example/org.example.MyService"),
        )
        assertNull(KeytaoVoiceSupport.normalizeComponentName("   "))
        assertEquals(
            "org.example.VoiceSettings",
            KeytaoVoiceSupport.resolveSettingsActivityClass("org.example", ".VoiceSettings"),
        )
        assertEquals(
            "org.example.VoiceSettings",
            KeytaoVoiceSupport.resolveSettingsActivityClass("org.example", "VoiceSettings"),
        )
        assertEquals(
            "com.other.Settings",
            KeytaoVoiceSupport.resolveSettingsActivityClass("org.example", "com.other.Settings"),
        )
    }

    @Test
    fun `no speech timeout triggers at 3 seconds after ready and resets once speech starts`() {
        val voice = KeytaoVoiceInput()
        val editor = Any()
        val token = voice.start(editor)

        // Not ready yet -> should not time out while the engine is still initializing.
        assertFalse(voice.shouldTimeoutForNoSpeech(token, 10_000L))

        // Engine ready at t = 1_000ms -> arms countdown once.
        assertTrue(voice.markReady(token, 1_000L))
        assertFalse(voice.markReady(token, 2_000L))

        // Premature engine stop at t = 2_200ms (1.2s elapsed) gets 1_800ms remaining retry budget.
        voice.transcribe()
        assertEquals(1_800L, voice.consumePrematureNoSpeechRetry(token, 2_200L))
        assertEquals(KeytaoVoiceInput.State.RECORDING, voice.state)
        assertFalse(voice.shouldTimeoutForNoSpeech(token, 3_999L))

        // Reaches 3s with no speech -> should auto-close cleanly and no longer retry.
        assertTrue(voice.shouldTimeoutForNoSpeech(token, 4_000L))
        assertNull(voice.consumePrematureNoSpeechRetry(token, 4_000L))

        // Starting speech cancels no-speech timeout and blocks retries.
        assertTrue(voice.markSpeechDetected(token))
        assertFalse(voice.markSpeechDetected(token))
        assertFalse(voice.shouldTimeoutForNoSpeech(token, 10_000L))
        assertNull(voice.consumePrematureNoSpeechRetry(token, 2_500L))
    }

    @Test
    fun `rms calibration ignores steady background noise and detects real speech`() {
        val voice = KeytaoVoiceInput()
        val token = voice.start()
        assertTrue(voice.markReady(token, 1_000L))

        // Steady ambient noise (~5 dB) does not falsely cancel the 3s silence timeout.
        repeat(8) {
            assertFalse(voice.onRmsLevel(token, 5.0f))
        }
        assertTrue(voice.shouldTimeoutForNoSpeech(token, 4_000L))

        // Sustained vocal energy (+4 dB above ambient baseline) marks speech detected.
        assertFalse(voice.onRmsLevel(token, 9.5f))
        assertFalse(voice.onRmsLevel(token, 9.8f))
        assertTrue(voice.onRmsLevel(token, 10.0f))
        assertFalse(voice.shouldTimeoutForNoSpeech(token, 10_000L))
    }

    @Test
    fun `sensevoice ready requires permission and installed model without system fallback`() {
        val ready = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = false,
            engines = emptyList(),
            configuredComponent = null,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            preferredComponent = KeytaoVoiceSupport.senseVoiceEngineId,
            senseVoiceInstalled = true,
        )
        assertTrue(ready.ready)
        assertTrue(ready.usesSenseVoice)
        assertTrue(ready.senseVoiceInstalled)
        assertEquals("SenseVoice", ready.selectedEngineName)
        assertEquals(KeytaoVoiceSupport.senseVoiceEngineId, ready.preferredEngineComponent)
        assertFalse(ready.hasModelSettings)
        assertFalse(ready.selectionInvalid)

        val missingModel = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(VoiceEngineInfo("Google", "com.google.android.tts", "com.google.android.tts/.Svc")),
            configuredComponent = "com.google.android.tts/.Svc",
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            preferredComponent = KeytaoVoiceSupport.senseVoiceEngineId,
            senseVoiceInstalled = false,
        )
        assertFalse(missingModel.ready)
        assertTrue(missingModel.usesSenseVoice)
        assertFalse(missingModel.senseVoiceInstalled)
        assertEquals(KeytaoVoiceSupport.senseVoiceEngineId, missingModel.preferredEngineComponent)
        assertFalse(missingModel.usesSystemDefault)
        assertFalse(missingModel.hasModelSettings)

        val missingPermission = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = false,
            engines = emptyList(),
            configuredComponent = null,
            permissionGranted = false,
            permissionPermanentlyDenied = false,
            preferredComponent = KeytaoVoiceSupport.senseVoiceEngineId,
            senseVoiceInstalled = true,
        )
        assertFalse(missingPermission.ready)
        assertTrue(missingPermission.usesSenseVoice)

        val noSystemButModelInstalled = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = false,
            engines = emptyList(),
            configuredComponent = null,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            preferredComponent = null,
            senseVoiceInstalled = true,
            tinyAsrInstalled = true,
        )
        assertFalse(noSystemButModelInstalled.ready)
        assertFalse(noSystemButModelInstalled.usesSenseVoice)
        assertFalse(noSystemButModelInstalled.usesTinyAsr)
        assertTrue(noSystemButModelInstalled.senseVoiceInstalled)
        assertTrue(noSystemButModelInstalled.tinyAsrInstalled)
    }

    @Test
    fun `tinyasr status map mirrors sensevoice fields without cross fallback`() {
        val google = VoiceEngineInfo("Google", "com.google.android.tts", "com.google.android.tts/.Svc")

        val ready = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = false,
            engines = emptyList(),
            configuredComponent = null,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            preferredComponent = KeytaoVoiceSupport.tinyAsrEngineId,
            senseVoiceSupported = true,
            senseVoiceInstalled = false,
            tinyAsrSupported = true,
            tinyAsrInstalled = true,
        )
        assertTrue(ready.ready)
        assertTrue(ready.usesTinyAsr)
        assertFalse(ready.usesSenseVoice)
        assertTrue(ready.tinyAsrSupported)
        assertTrue(ready.tinyAsrInstalled)
        assertFalse(ready.senseVoiceInstalled)
        assertEquals("TinyASR", ready.selectedEngineName)
        assertEquals(KeytaoVoiceSupport.tinyAsrEngineId, ready.preferredEngineComponent)
        assertFalse(ready.hasModelSettings)
        assertFalse(ready.selectionInvalid)
        val map = ready.toMap()
        assertEquals(true, map["usesTinyAsr"])
        assertEquals(true, map["tinyAsrSupported"])
        assertEquals(true, map["tinyAsrInstalled"])
        assertEquals(false, map["usesSenseVoice"])
        assertEquals(true, map["senseVoiceSupported"])
        assertEquals(false, map["senseVoiceInstalled"])
        assertEquals(true, map["ready"])
        assertEquals("TinyASR", map["selectedEngineName"])

        // TinyASR chosen, TinyASR missing, SenseVoice installed -> NOT ready, no fallback.
        val missingTinyAsr = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(google),
            configuredComponent = google.component,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            preferredComponent = KeytaoVoiceSupport.tinyAsrEngineId,
            senseVoiceSupported = true,
            senseVoiceInstalled = true,
            tinyAsrSupported = true,
            tinyAsrInstalled = false,
        )
        assertFalse(missingTinyAsr.ready)
        assertFalse(missingTinyAsr.recognitionAvailable)
        assertTrue(missingTinyAsr.usesTinyAsr)
        assertFalse(missingTinyAsr.tinyAsrInstalled)
        assertTrue(missingTinyAsr.senseVoiceInstalled)
        assertEquals("TinyASR", missingTinyAsr.selectedEngineName)
        assertFalse(missingTinyAsr.selectionInvalid)

        // TinyASR unsupported ABI -> selectionInvalid, not installed even if files exist.
        val unsupported = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = true,
            engines = listOf(google),
            configuredComponent = google.component,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            preferredComponent = KeytaoVoiceSupport.tinyAsrEngineId,
            senseVoiceSupported = false,
            senseVoiceInstalled = true,
            tinyAsrSupported = false,
            tinyAsrInstalled = true,
        )
        assertFalse(unsupported.ready)
        assertTrue(unsupported.selectionInvalid)
        assertFalse(unsupported.tinyAsrSupported)
        assertFalse(unsupported.tinyAsrInstalled)
        assertEquals("TinyASR", unsupported.selectedEngineName)

        // Other value than the two stays a system component.
        val unknown = KeytaoVoiceSupport.resolveStatus(
            enabled = true,
            recognitionAvailable = false,
            engines = listOf(google),
            configuredComponent = google.component,
            permissionGranted = true,
            permissionPermanentlyDenied = false,
            preferredComponent = "keytao:other",
            senseVoiceSupported = true,
            senseVoiceInstalled = true,
            tinyAsrSupported = true,
            tinyAsrInstalled = true,
        )
        assertFalse(unknown.usesSenseVoice)
        assertFalse(unknown.usesTinyAsr)
        assertTrue(unknown.selectionInvalid)
        assertFalse(unknown.ready)
    }

    @Test
    fun `resolveModelSpecFromPath reads matching manifest version and guards dir mismatch`() {
        val root = java.nio.file.Files.createTempDirectory("keytao-model-spec-test").toFile()
        try {
            val tinyDir = java.io.File(root, "tinyasr").apply { mkdirs() }
            val v1Dir = java.io.File(tinyDir, "aaaa1111bbbb2222").apply { mkdirs() }
            val cfgV1 = java.io.File(v1Dir, "tinyasr.json").apply { writeText("{}") }
            val manifest = java.io.File(tinyDir, "installed.json")
            manifest.writeText("""{"version":"aaaa1111bbbb2222","dir":"aaaa1111bbbb2222","fileName":"tinyasr.json"}""")

            val spec1 = KeytaoVoiceSupport.resolveModelSpecFromPath(cfgV1.absolutePath)
            assertEquals(cfgV1.absolutePath, spec1.path)
            assertEquals("aaaa1111bbbb2222", spec1.version)

            // If installed.json raced ahead to v2, keep v1's dir name instead of pairing v1 path with v2 version.
            manifest.writeText("""{"version":"cccc3333dddd4444","dir":"cccc3333dddd4444","fileName":"tinyasr.json"}""")
            val specRaced = KeytaoVoiceSupport.resolveModelSpecFromPath(cfgV1.absolutePath)
            assertEquals("aaaa1111bbbb2222", specRaced.version)
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun `voice bar wave model eases smoothly between levels and stops when idle`() {
        val wave = KeytaoVoiceBarWaveModel()
        assertFalse(wave.shouldAnimate)

        wave.setState(KeytaoVoiceInput.State.RECORDING)
        assertTrue(wave.shouldAnimate)
        assertTrue(wave.pushRmsDb(10f)) // normalized = 1.0 at newest slot

        // After one 16 ms frame, newest bar moves partway toward 1.0 (eased, not an instant jump).
        wave.stepEasing(16L)
        val afterOne = wave.displayedLevel(wave.barCount - 1)
        assertTrue("Expected eased attack in (0.1, 0.9), got $afterOne", afterOne > 0.1f && afterOne < 0.9f)

        // Continued frames converge smoothly toward target.
        repeat(10) { wave.stepEasing(16L) }
        val converged = wave.displayedLevel(wave.barCount - 1)
        assertTrue("Expected convergence > 0.95, got $converged", converged > 0.95f)

        // Transitioning back to IDLE resets and stops animation completely.
        wave.setState(KeytaoVoiceInput.State.IDLE)
        assertFalse(wave.shouldAnimate)
        assertEquals(0f, wave.displayedLevel(wave.barCount - 1), 1e-6f)
    }

    @Test
    fun `second finger on close cancels and close circle beats floating resize edge inside circle`() {
        val closeLeft = 246f
        val closeTop = 4f
        val closeRight = 294f
        val closeBottom = 34f
        // Second finger (ACTION_POINTER_DOWN) on close cancels both while recording and transcribing.
        assertEquals(
            KeytaoVoiceBarHitTest.TouchAction.CANCEL,
            KeytaoVoiceBarHitTest.touchActionForEvent(
                actionMasked = android.view.MotionEvent.ACTION_POINTER_DOWN,
                x = 270f,
                y = 19f,
                closeLeft = closeLeft,
                closeTop = closeTop,
                closeRight = closeRight,
                closeBottom = closeBottom,
                voiceState = KeytaoVoiceInput.State.TRANSCRIBING,
            ),
        )
        assertEquals(
            KeytaoVoiceBarHitTest.TouchAction.STOP,
            KeytaoVoiceBarHitTest.touchActionForEvent(
                actionMasked = android.view.MotionEvent.ACTION_DOWN,
                x = 120f,
                y = 19f,
                closeLeft = closeLeft,
                closeTop = closeTop,
                closeRight = closeRight,
                closeBottom = closeBottom,
                voiceState = KeytaoVoiceInput.State.RECORDING,
            ),
        )

        // Floating 18 dp top/right resize overlap: inside the drawn close circle wins for X,
        // while the outer top-right corner outside the circle still belongs to floating resize.
        assertTrue(
            KeytaoVoiceBarHitTest.isInsideCloseCircle(
                x = 270f,
                y = 10f, // inside 18 dp top band AND inside circle (center 270,19 r=15)
                closeLeft = closeLeft,
                closeTop = closeTop,
                closeRight = closeRight,
                closeBottom = closeBottom,
            ),
        )
        assertFalse(
            KeytaoVoiceBarHitTest.isInsideCloseCircle(
                x = 298f,
                y = 2f, // top-right corner outside circle -> floating resize still wins
                closeLeft = closeLeft,
                closeTop = closeTop,
                closeRight = closeRight,
                closeBottom = closeBottom,
            ),
        )
    }
}
