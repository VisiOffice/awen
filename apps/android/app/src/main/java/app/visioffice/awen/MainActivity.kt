package app.visioffice.awen

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.viewModels
import androidx.browser.customtabs.CustomTabsIntent
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import app.visioffice.awen.ui.AwenViewModel
import app.visioffice.awen.ui.SignInScreen
import app.visioffice.awen.ui.WorkspaceScreen
import app.visioffice.awen.ui.theme.AwenTheme

class MainActivity : ComponentActivity() {
    private val vm: AwenViewModel by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        vm.handleAuthCallback(intent?.data)

        setContent {
            AwenTheme {
                val state by vm.state.collectAsState()
                if (state.isSignedIn) {
                    WorkspaceScreen(vm = vm, state = state)
                } else {
                    SignInScreen(
                        state = state,
                        onServerUrlChange = vm::setServerUrl,
                        onStartOidc = {
                            val url = vm.nativeLoginUrl()
                            CustomTabsIntent.Builder().build().launchUrl(this, Uri.parse(url))
                        },
                        onTokenSignIn = vm::signInWithToken,
                    )
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        vm.handleAuthCallback(intent.data)
    }
}
