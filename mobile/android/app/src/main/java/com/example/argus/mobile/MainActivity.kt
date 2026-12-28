package com.example.argus.mobile

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import com.example.argus.mobile.ui.ArgusApp
import com.example.argus.mobile.ui.theme.ArgusTheme

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        // Draw behind the system bars; each screen pads its content with window insets.
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        setContent {
            ArgusTheme {
                ArgusApp()
            }
        }
    }
}
