# Keep the JNI bridge and IME runtime names stable.
-keep class ink.rea.keytao_app.** { *; }

# Keep the SenseVoice JNI bridge and callback invoked from libkeytao_speech.so.
-keep class ink.rea.keytao_app.speech.NativeSpeech { *; }
-keep interface ink.rea.keytao_app.speech.SpeechUpdateListener {
    void onUpdate(java.lang.String, java.lang.String, float, boolean, int);
}
-keepclassmembers class * implements ink.rea.keytao_app.speech.SpeechUpdateListener {
    public void onUpdate(java.lang.String, java.lang.String, float, boolean, int);
}
