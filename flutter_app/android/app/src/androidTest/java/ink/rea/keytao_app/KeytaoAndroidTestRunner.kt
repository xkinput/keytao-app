package ink.rea.keytao_app

import android.app.Activity
import android.os.Bundle
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.MonitoringInstrumentation
import org.junit.runner.JUnitCore
import org.junit.runner.Request
import org.junit.runner.notification.Failure
import org.junit.runner.notification.RunListener

/**
 * Lightweight JUnit4 instrumentation runner built directly on `androidx.test:monitor`
 * and JUnit4 so instrumentation tests run without requiring `androidx.test:runner`.
 */
class KeytaoAndroidTestRunner : MonitoringInstrumentation() {
    private var arguments: Bundle = Bundle.EMPTY

    override fun onCreate(arguments: Bundle) {
        this.arguments = arguments
        InstrumentationRegistry.registerInstance(this, arguments)
        super.onCreate(arguments)
        start()
    }

    override fun onStart() {
        super.onStart()
        val results = Bundle()
        val classArg = arguments.getString("class").orEmpty().trim()
        if (classArg.isEmpty()) {
            results.putString("stream", "Missing -e class <fully.qualified.TestClass[#method]>\n")
            finish(Activity.RESULT_CANCELED, results)
            return
        }
        val (className, methodName) = if ('#' in classArg) {
            classArg.substringBefore('#') to classArg.substringAfter('#')
        } else {
            classArg to null
        }
        val output = StringBuilder()
        var exitCode = Activity.RESULT_OK
        try {
            val clazz = Class.forName(className, true, context.classLoader)
            val request = if (methodName.isNullOrEmpty()) {
                Request.aClass(clazz)
            } else {
                Request.method(clazz, methodName)
            }
            val core = JUnitCore()
            core.addListener(object : RunListener() {
                override fun testFailure(failure: Failure) {
                    output.append("FAIL ").append(failure.testHeader).append('\n')
                    output.append(failure.trace).append('\n')
                }
            })
            val result = core.run(request)
            output.append(
                "Tests run: ${result.runCount}, Failures: ${result.failureCount}, " +
                    "Ignored: ${result.ignoreCount}, Time: ${result.runTime}ms\n",
            )
            if (!result.wasSuccessful()) {
                exitCode = Activity.RESULT_CANCELED
            }
        } catch (t: Throwable) {
            output.append("RUNNER ERROR: ").append(t.stackTraceToString()).append('\n')
            exitCode = Activity.RESULT_CANCELED
        }
        results.putString("stream", output.toString())
        finish(exitCode, results)
    }
}
