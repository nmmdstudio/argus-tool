package com.example.argus.mobile.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.PrimaryTabRow
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Tab
import androidx.compose.material3.Text
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.example.argus.mobile.data.DiscoveredHost
import com.example.argus.mobile.data.Fingerprint
import com.example.argus.mobile.data.PairedHost
import com.example.argus.mobile.data.PairingPayload
import com.example.argus.mobile.data.SyncConstants
import com.example.argus.mobile.data.SyncPermission
import com.example.argus.mobile.data.SyncProtocolException
import com.example.argus.mobile.ui.theme.ArgusType
import kotlinx.coroutines.launch

private const val TAB_PASTE_MANUAL = 0
private const val TAB_SCAN = 1

/**
 * Pairing sheet. Every route (pasted code, manual fields, scanned QR) ends in the same
 * [PairingPayload], so validation and storage happen in one place.
 *
 * @param prefill a host found by discovery; fills in its name, address and port.
 * @param onPair stores the pairing; fails when the token cannot be encrypted.
 */
@OptIn(ExperimentalMaterial3Api::class) // ModalBottomSheet, PrimaryTabRow
@Composable
fun PairHostSheet(
    prefill: DiscoveredHost?,
    onPair: suspend (PairingPayload, fallbackName: String?) -> Result<PairedHost>,
    onDismiss: () -> Unit,
    onPaired: (PairedHost) -> Unit,
) {
    // Hidden or fully expanded only: the form is too short for a half-height stop to be useful.
    val sheetState = rememberBottomSheetState(SheetValue.Hidden, setOf(SheetValue.Hidden, SheetValue.Expanded))
    val scope = rememberCoroutineScope()
    var selectedTab by rememberSaveable { mutableIntStateOf(TAB_PASTE_MANUAL) }
    var error by rememberSaveable { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }

    fun submit(payload: PairingPayload) {
        if (busy) return
        busy = true
        scope.launch {
            val result = onPair(payload, prefill?.name)
            busy = false
            result.fold(
                onSuccess = onPaired,
                onFailure = { error = "This device could not store the pairing token securely. Try again." },
            )
        }
    }

    /** Decodes pairing-code text; returns false and explains when it is not a pairing code. */
    fun submitCode(text: String): Boolean {
        val payload = try {
            PairingPayload.decode(text)
        } catch (failure: SyncProtocolException) {
            error = describe(failure)
            return false
        }
        if (!Fingerprint.isValid(payload.fp)) {
            error = "The pairing code has an invalid certificate fingerprint."
            return false
        }
        error = null
        submit(payload)
        return true
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .imePadding()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 24.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(
                "Pair a Mac",
                style = MaterialTheme.typography.headlineSmall,
                modifier = Modifier.semantics { heading() },
            )
            if (prefill != null) {
                Text(
                    "Found “${prefill.name}” on your network. Discovery doesn't share credentials: scan " +
                        "or paste the pairing code shown by Argus on that Mac to finish.",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }

            PrimaryTabRow(
                selectedTabIndex = selectedTab,
                containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
            ) {
                Tab(
                    selected = selectedTab == TAB_PASTE_MANUAL,
                    onClick = {
                        selectedTab = TAB_PASTE_MANUAL
                        error = null
                    },
                    text = { Text("Paste / Manual") },
                )
                Tab(
                    selected = selectedTab == TAB_SCAN,
                    onClick = {
                        selectedTab = TAB_SCAN
                        error = null
                    },
                    text = { Text("Scan QR") },
                )
            }

            error?.let { message ->
                Surface(
                    color = MaterialTheme.colorScheme.errorContainer,
                    contentColor = MaterialTheme.colorScheme.onErrorContainer,
                    shape = MaterialTheme.shapes.medium,
                    modifier = Modifier
                        .fillMaxWidth()
                        .semantics { liveRegion = LiveRegionMode.Polite },
                ) {
                    Text(message, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.padding(12.dp))
                }
            }

            when (selectedTab) {
                TAB_PASTE_MANUAL -> PasteManualTab(
                    prefill = prefill,
                    enabled = !busy,
                    onSubmitCode = { submitCode(it) },
                    onSubmitManual = { payload ->
                        error = null
                        submit(payload)
                    },
                    onInvalid = { error = it },
                )
                else -> QrScannerPane(
                    // Keep scanning after an unreadable or foreign QR code; stop once one is accepted.
                    onCode = { text -> submitCode(text) },
                    onUseManualEntry = { selectedTab = TAB_PASTE_MANUAL },
                )
            }
        }
    }
}

private fun describe(failure: SyncProtocolException): String = when (failure) {
    is SyncProtocolException.UnsupportedVersion ->
        "This pairing code uses protocol version ${failure.version}, which this app does not support. " +
            "Update Argus on both devices."
    is SyncProtocolException.MissingHosts -> "This pairing code lists no host address."
    is SyncProtocolException.MissingField -> "This pairing code is incomplete (missing “${failure.field}”)."
    is SyncProtocolException.InvalidEncoding,
    is SyncProtocolException.UnknownFrameType,
    -> "That is not an Argus pairing code."
}

@OptIn(ExperimentalMaterial3Api::class) // SegmentedButton
@Composable
private fun PasteManualTab(
    prefill: DiscoveredHost?,
    enabled: Boolean,
    onSubmitCode: (String) -> Unit,
    onSubmitManual: (PairingPayload) -> Unit,
    onInvalid: (String) -> Unit,
) {
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()

    // The pairing code and the token are secrets: they are kept out of saved instance state.
    var code by remember { mutableStateOf("") }
    var name by rememberSaveable { mutableStateOf(prefill?.name.orEmpty()) }
    var hosts by rememberSaveable { mutableStateOf(prefill?.host.orEmpty()) }
    var port by rememberSaveable {
        mutableStateOf((prefill?.port?.takeIf { it > 0 } ?: SyncConstants.DEFAULT_PORT).toString())
    }
    var fingerprint by rememberSaveable { mutableStateOf("") }
    var token by remember { mutableStateOf("") }
    var permission by rememberSaveable { mutableStateOf(SyncPermission.RO) }

    val noSuggestions = KeyboardOptions(
        capitalization = KeyboardCapitalization.None,
        autoCorrectEnabled = false,
        keyboardType = KeyboardType.Ascii,
        imeAction = ImeAction.Next,
    )

    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        SheetSectionTitle("Pairing code")
        Text(
            "Copy the pairing code from Argus on your Mac and paste it here.",
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        OutlinedTextField(
            value = code,
            onValueChange = { code = it },
            label = { Text("Pairing code (JSON)") },
            textStyle = ArgusType.mono,
            minLines = 3,
            maxLines = 6,
            keyboardOptions = noSuggestions.copy(imeAction = ImeAction.Default),
            modifier = Modifier.fillMaxWidth(),
        )
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            OutlinedButton(
                onClick = {
                    scope.launch {
                        val clip = clipboard.getClipEntry()?.clipData
                        val pasted = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString()
                        if (pasted.isNullOrBlank()) onInvalid("The clipboard has no text to paste.") else code = pasted
                    }
                },
                modifier = Modifier.weight(1f),
            ) { Text("Paste") }
            Button(
                onClick = { onSubmitCode(code) },
                enabled = enabled && code.isNotBlank(),
                modifier = Modifier.weight(1f),
            ) { Text("Decode & Pair") }
        }

        Spacer(Modifier.height(4.dp))
        HorizontalDivider()
        SheetSectionTitle("Manual entry")

        OutlinedTextField(
            value = name,
            onValueChange = { name = it },
            label = { Text("Name") },
            singleLine = true,
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Words, imeAction = ImeAction.Next),
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = hosts,
            onValueChange = { hosts = it },
            label = { Text("Host or Tailscale IP") },
            supportingText = {
                Text("Separate several addresses with commas; they are tried in order (a LAN IP, then a Tailscale IP).")
            },
            textStyle = ArgusType.mono,
            singleLine = true,
            keyboardOptions = noSuggestions.copy(keyboardType = KeyboardType.Uri),
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = port,
            onValueChange = { input -> port = input.filter(Char::isDigit).take(5) },
            label = { Text("Port") },
            textStyle = ArgusType.mono,
            singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number, imeAction = ImeAction.Next),
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = fingerprint,
            onValueChange = { fingerprint = it },
            label = { Text("Fingerprint (SHA-256)") },
            supportingText = { Text("64 hexadecimal characters, shown by Argus on the Mac.") },
            textStyle = ArgusType.mono,
            minLines = 2,
            maxLines = 3,
            keyboardOptions = noSuggestions,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = token,
            onValueChange = { token = it },
            label = { Text("Token") },
            textStyle = ArgusType.mono,
            singleLine = true,
            visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(
                autoCorrectEnabled = false,
                keyboardType = KeyboardType.Password,
                imeAction = ImeAction.Done,
            ),
            modifier = Modifier.fillMaxWidth(),
        )

        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            val options = listOf(SyncPermission.RO to "Read-only (RO)", SyncPermission.RW to "Remote stop (RW)")
            options.forEachIndexed { index, (option, label) ->
                SegmentedButton(
                    selected = permission == option,
                    onClick = { permission = option },
                    shape = SegmentedButtonDefaults.itemShape(index = index, count = options.size),
                    label = { Text(label) },
                )
            }
        }
        Text(
            "The Mac decides what this device may do. This setting only records what it granted you.",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )

        Button(
            onClick = {
                when (val result = buildManualPayload(name, hosts, port, fingerprint, token, permission)) {
                    is ManualEntry.Valid -> onSubmitManual(result.payload)
                    is ManualEntry.Invalid -> onInvalid(result.message)
                }
            },
            enabled = enabled,
            modifier = Modifier.fillMaxWidth(),
        ) { Text("Pair") }
    }
}

@Composable
private fun SheetSectionTitle(text: String) {
    Text(text, style = MaterialTheme.typography.titleMedium, modifier = Modifier.semantics { heading() })
}

internal sealed interface ManualEntry {
    data class Valid(val payload: PairingPayload) : ManualEntry

    data class Invalid(val message: String) : ManualEntry
}

/** Validates the manual fields and turns them into the same payload a pairing code produces. */
internal fun buildManualPayload(
    name: String,
    hosts: String,
    port: String,
    fingerprint: String,
    token: String,
    permission: SyncPermission,
): ManualEntry {
    val addresses = hosts.split(',', ';', ' ', '\n').map { it.trim() }.filter { it.isNotEmpty() }
    if (addresses.isEmpty()) return ManualEntry.Invalid("Enter the host address or Tailscale IP.")
    val portNumber = port.trim().toIntOrNull()?.takeIf { it in 1..65_535 }
        ?: return ManualEntry.Invalid("Enter a port between 1 and 65535.")
    val normalizedFingerprint = Fingerprint.normalize(fingerprint)
    if (!Fingerprint.isValid(normalizedFingerprint)) {
        return ManualEntry.Invalid("The fingerprint must be the 64 hexadecimal characters shown by Argus on the Mac.")
    }
    val trimmedToken = token.trim()
    if (trimmedToken.isEmpty()) return ManualEntry.Invalid("Enter the pairing token.")
    return ManualEntry.Valid(
        PairingPayload(
            hosts = addresses,
            port = portNumber,
            fp = normalizedFingerprint,
            tok = trimmedToken,
            perm = permission,
            name = name.trim().takeIf { it.isNotEmpty() },
        ),
    )
}
