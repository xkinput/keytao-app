package ink.rea.keytao_app

/** Mirrors ClipDescription.compareMimeTypes without Android runtime calls in JVM tests. */
internal fun mimeAccepted(itemMime: String, editorMimes: Array<String>): Boolean = editorMimes.any { accepted ->
    accepted == "*/*" || accepted == itemMime ||
        (accepted.endsWith("/*") && itemMime.startsWith(accepted.dropLast(1)))
}
