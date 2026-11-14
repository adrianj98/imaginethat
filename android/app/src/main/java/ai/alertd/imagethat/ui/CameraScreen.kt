package ai.alertd.imagethat.ui

import ai.alertd.imagethat.ImageThatApp
import ai.alertd.imagethat.camera.AndroidCameraRadio
import ai.alertd.imagethat.camera.CameraPanel
import ai.alertd.imagethat.camera.CameraStatus
import ai.alertd.imagethat.camera.CameraViewModel
import ai.alertd.imagethat.ui.components.CardRow
import ai.alertd.imagethat.ui.components.ErrorText
import ai.alertd.imagethat.ui.components.FootnoteText
import ai.alertd.imagethat.ui.components.Gap
import ai.alertd.imagethat.ui.components.GroupCard
import ai.alertd.imagethat.ui.components.InsetDivider
import ai.alertd.imagethat.ui.components.OutlinePill
import ai.alertd.imagethat.ui.components.PasswordInput
import ai.alertd.imagethat.ui.components.PillButton
import ai.alertd.imagethat.ui.components.RowValue
import ai.alertd.imagethat.ui.components.ScreenTitle
import ai.alertd.imagethat.ui.components.SectionLabel
import ai.alertd.imagethat.ui.components.TopBar
import ai.alertd.imagethat.ui.theme.Palette
import android.graphics.BitmapFactory
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay

/** Cameras in Bluetooth reach, with shutter, status, settings and live preview. */
@Composable
fun CameraScreen(onBack: () -> Unit) {
    val context = LocalContext.current
    val container = (context.applicationContext as ImageThatApp).container
    val repo = container.cameras
    val scope = rememberCoroutineScope()
    val wifi = container.cameraWifi
    val vm = remember { CameraViewModel(repo, wifi, scope) }
    val cameras by repo.cameras.collectAsState()
    val problem by repo.problem.collectAsState()
    val message by vm.message.collectAsState()
    var bluetooth by remember { mutableStateOf(container.cameraBluetooth) }

    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { repo.rescan() }
    LaunchedEffect(Unit) {
        repo.start(bluetooth)
        if (bluetooth && !AndroidCameraRadio(context).permissionsGranted()) {
            ask.launch(AndroidCameraRadio.requiredPermissions().toTypedArray())
        }
    }
    val activity = context as? android.app.Activity
    DisposableEffect(Unit) {
        onDispose {
            vm.stopPreview("")
            // A rotation recreates the screen; stay on the camera's Wi-Fi through it.
            if (activity?.isChangingConfigurations != true) {
                repo.stop()
                vm.leaveWifi()
            }
        }
    }

    Column(
        Modifier.fillMaxSize().background(Palette.Background).verticalScroll(rememberScrollState())
            .statusBarsPadding().navigationBarsPadding().padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 32.dp),
    ) {
        TopBar(onBack, backTag = "camera-back")
        Column(Modifier.padding(horizontal = 8.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Gap(4.dp)
            ScreenTitle("Cameras", subtitle = "Control an Insta360 X5 nearby")
            GroupCard {
                CardRow(
                    "Control cameras over Bluetooth",
                    subtitle = "Shutter and status without leaving your Wi-Fi",
                    trailing = {
                        Switch(bluetooth, onCheckedChange = {
                            bluetooth = it
                            container.cameraBluetooth = it
                            repo.setBluetooth(it)
                        }, Modifier.testTag("camera-bluetooth"))
                    },
                )
            }
            problem?.let { p ->
                FootnoteText(p)
                OutlinePill("Allow", { ask.launch(AndroidCameraRadio.requiredPermissions().toTypedArray()) })
            }
            if (cameras.isEmpty() && problem == null && bluetooth) {
                FootnoteText("Switch the camera on. It appears here when it is in Bluetooth reach.")
            }
            cameras.forEach { CameraCard(it, vm) }
            message?.let { ErrorText(it) }
        }
    }
}

@Composable
private fun CameraCard(camera: CameraStatus, vm: CameraViewModel) {
    val panel = CameraPanel(camera)
    val busy by vm.busy.collectAsState()
    val settings by vm.settings.collectAsState()
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    var asking by remember { mutableStateOf(false) }
    var password by remember { mutableStateOf("") }
    var previewAsked by remember { mutableStateOf(false) }
    var previewOn by remember { mutableStateOf(false) }
    var frame by remember { mutableStateOf<ImageBitmap?>(null) }

    LaunchedEffect(camera.recording) {
        while (camera.recording) {
            now = System.currentTimeMillis()
            delay(1000)
        }
    }
    LaunchedEffect(camera.wifi) { if (camera.wifi) vm.loadSettings(camera.id) }
    LaunchedEffect(previewOn) {
        while (previewOn) {
            vm.previewFrame(camera.id)?.let { b -> BitmapFactory.decodeByteArray(b, 0, b.size)?.let { frame = it.asImageBitmap() } }
            delay(100) // 10 frames a second
        }
    }

    SectionLabel(camera.name)
    GroupCard {
        CardRow("Battery", trailing = { RowValue(panel.batteryText) })
        InsetDivider()
        CardRow("Free space", trailing = { RowValue(panel.freeText) })
        InsetDivider()
        CardRow("Recording", trailing = { RowValue(panel.elapsedText(now) ?: "No") })
        InsetDivider()
        CardRow("Connection", trailing = {
            RowValue(listOfNotNull("Bluetooth".takeIf { camera.bluetooth }, "Wi-Fi".takeIf { camera.wifi })
                .joinToString(" and ").ifEmpty { "None" })
        })
        if (camera.lastFile.isNotEmpty()) {
            InsetDivider()
            CardRow("Last clip", subtitle = camera.lastFile)
        }
    }
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        PillButton(panel.recordTitle, { vm.shutter(camera.id, if (camera.recording) "stop" else "start") },
            Modifier.weight(1f).testTag("camera-record"), enabled = panel.canRecord && !busy)
        PillButton("Photo", { vm.shutter(camera.id, "photo") }, Modifier.weight(1f).testTag("camera-photo"),
            enabled = panel.canPhoto && !busy)
    }
    panel.problemText?.let { ErrorText(it) }
    panel.recordHint?.let { FootnoteText(it) }
    panel.photoHint?.let { FootnoteText(it) }

    if (!camera.wifi) {
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            if (camera.bluetooth) OutlinePill("Turn On Camera Wi-Fi", { vm.wifiOn(camera.id) })
            OutlinePill("Join Camera Wi-Fi", {
                if (vm.passwordNeeded(camera.id)) asking = true else vm.joinWifi(camera.id, null)
            })
        }
        if (asking) {
            FootnoteText("The password for ${panel.wifiName} is shown on the camera.")
            PasswordInput(password, { password = it }, Modifier.fillMaxWidth(), tag = "camera-wifi-password")
            PillButton("Join", {
                vm.joinWifi(camera.id, password)
                password = ""
                asking = false
            }, enabled = password.length >= 8)
        }
    }

    settings.forEach { s ->
        var open by remember { mutableStateOf(false) }
        val hint = panel.settingHint(s)
        GroupCard {
            CardRow(s.label, subtitle = hint, onClick = if (hint == null && !busy) ({ open = true }) else null,
                trailing = { RowValue(s.value.ifEmpty { "—" }) })
        }
        DropdownMenu(open, { open = false }) {
            (s.choices ?: emptyList()).forEach { c ->
                DropdownMenuItem({ Text(c) }, { open = false; vm.set(camera.id, s.key, c) })
            }
        }
    }

    when {
        previewOn -> {
            frame?.let { Image(it, "Live preview", Modifier.fillMaxWidth(), contentScale = ContentScale.FillWidth) }
                ?: FootnoteText("Waiting for the camera…")
            OutlinePill("Stop Preview", { previewOn = false; previewAsked = false; frame = null; vm.stopPreview(camera.id) })
        }
        previewAsked -> {
            Text(CameraPanel.PREVIEW_NOTICE, style = MaterialTheme.typography.bodyMedium, color = Palette.TextSecondary)
            Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                OutlinePill("Show Preview", { vm.startPreview(camera.id) { previewOn = true } })
                OutlinePill("Cancel", { previewAsked = false })
            }
        }
        else -> OutlinePill("Live Preview", { previewAsked = true })
    }
}
