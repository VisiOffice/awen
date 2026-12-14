package app.visioffice.awen.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.visioffice.awen.ui.theme.AwenAccent
import app.visioffice.awen.ui.theme.AwenAgentCyan
import app.visioffice.awen.ui.theme.AwenBgRoot

@Composable
fun SignInScreen(
    state: AwenUiState,
    onServerUrlChange: (String) -> Unit,
    onStartOidc: () -> Unit,
    onTokenSignIn: (String) -> Unit,
) {
    var tokenMode by remember { mutableStateOf(false) }
    var manualToken by remember { mutableStateOf("") }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(AwenBgRoot)
            .padding(24.dp),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(16.dp),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Box(
                modifier = Modifier
                    .size(56.dp)
                    .background(
                        Brush.linearGradient(listOf(AwenAccent, AwenAgentCyan)),
                        shape = RoundedCornerShape(16.dp),
                    ),
                contentAlignment = Alignment.Center,
            ) {
                Text("A", fontSize = 26.sp, fontWeight = FontWeight.Bold, color = Color.White)
            }

            Text("Awen", style = MaterialTheme.typography.headlineLarge, fontWeight = FontWeight.Bold)
            Text(
                "Real-time team chat, AI agents, and live audio Jams.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.7f),
            )

            Spacer(Modifier.height(8.dp))

            OutlinedTextField(
                value = state.serverUrl,
                onValueChange = onServerUrlChange,
                label = { Text("Server URL") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )

            state.error?.let { err ->
                Text(err, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            }

            if (!tokenMode) {
                Button(
                    onClick = onStartOidc,
                    enabled = !state.isBusy,
                    modifier = Modifier.fillMaxWidth().height(50.dp),
                ) {
                    Text(if (state.isBusy) "Signing in..." else "Sign in with VisiOffice")
                }
            } else {
                OutlinedTextField(
                    value = manualToken,
                    onValueChange = { manualToken = it },
                    label = { Text("Bearer Token") },
                    visualTransformation = PasswordVisualTransformation(),
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Button(
                    onClick = { onTokenSignIn(manualToken) },
                    enabled = !state.isBusy && manualToken.isNotBlank(),
                    modifier = Modifier.fillMaxWidth().height(50.dp),
                ) {
                    Text("Connect with Token")
                }
            }

            TextButton(onClick = { tokenMode = !tokenMode }) {
                Text(if (tokenMode) "Use VisiOffice OIDC Sign-In" else "Self-hosted? Connect with Bearer Token")
            }
        }
    }
}
