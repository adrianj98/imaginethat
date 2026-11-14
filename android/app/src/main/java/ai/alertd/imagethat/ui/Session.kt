package ai.alertd.imagethat.ui

import ai.alertd.imagethat.ClipProvider
import ai.alertd.imagethat.data.VaultSource
import ai.alertd.imagethat.keys.AppUnlock
import ai.alertd.imagethat.keys.KeyVault
import ai.alertd.imagethat.keys.PasswordIds
import ai.alertd.imagethat.keys.SavedPasswords
import ai.alertd.imagethat.local.LocalVaults
import ai.alertd.imagethat.remote.ApiClient
import ai.alertd.imagethat.remote.ClientDecryptServer
import ai.alertd.imagethat.remote.ServerMode
import android.os.SystemClock
import androidx.fragment.app.FragmentActivity
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import mobile.Drive
import mobile.Mobile

/** Wakes the app after a delay even when its process is frozen (AlarmManager in the app). */
interface LockAlarm {
    fun schedule(delayMs: Long)
    fun cancel()

    object None : LockAlarm {
        override fun schedule(delayMs: Long) = Unit
        override fun cancel() = Unit
    }
}

sealed interface SessionEvent {
    /** A source reported it is locked (session expired); the UI goes back to its unlock prompt. */
    data class SourceLocked(val id: String) : SessionEvent
    object AllLocked : SessionEvent
}

/**
 * A connected remote server; [key] is the saved server's id, or a random one for an unsaved server.
 * [api] speaks the server-decrypt API; a client-decrypt server is spoken to through the Go engine
 * ([client]). For a client-decrypt server [mode] is set once known, and the access password is held
 * here in memory to log in again after the server's idle timeout; [forgetAccess] zeroes it.
 */
class RemoteServer(val key: String, val label: String, val url: String, val api: ApiClient) {
    val client = ClientDecryptServer(url, api.pin)
    @Volatile var mode: ServerMode? = null
    private var access: CharArray? = null

    @Synchronized fun setAccess(password: CharArray) {
        access?.fill('\u0000')
        access = password.copyOf()
    }

    /** A copy the caller must zero, or null when not logged in. */
    @Synchronized fun accessCopy(): CharArray? = access?.copyOf()

    @Synchronized fun forgetAccess() {
        access?.fill('\u0000')
        access = null
    }
}

/**
 * App-scoped holder of everything that is unlocked: the app lock itself (with the saved passwords
 * decrypted for this session), open [VaultSource]s and connected [ApiClient]s. Nothing here is
 * persisted. [lockAll] drops it all and puts the app back behind its lock screen.
 *
 * Auto-lock is deadline based on an injectable [clock] (milliseconds): the app
 * calls [tick] periodically and [onForeground] on return. A backgrounded
 * process can be frozen (cached-app freezer), which stops [tick], so
 * [onBackground] also arms [alarm]; its broadcast thaws the process and calls
 * [onAlarm], which locks. [onForeground] stays the backstop.
 */
class Session(
    val keys: KeyVault,
    val local: LocalVaults,
    private val clock: () -> Long = { SystemClock.elapsedRealtime() },
    private val clearImageCache: () -> Unit = {},
    /** True when the app lock can authenticate (strong biometric, or a device credential on API 30+). */
    val appLockAvailable: () -> Boolean = { true },
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default),
    idleTimeoutMs: Long = IDLE_TIMEOUT_MS,
    private val backgroundTimeoutMs: Long = BACKGROUND_TIMEOUT_MS,
    private val alarm: LockAlarm = LockAlarm.None,
) {
    /** The configurable idle timeout (AppState.idleTimeoutMinutes); takes effect on the next [tick]. */
    @Volatile var idleTimeoutMs: Long = idleTimeoutMs
        private set

    val idleTimeoutMinutes: Int get() = (idleTimeoutMs / 60_000L).toInt()

    /** Applies the saved idle timeout. Reads the encrypted state file, so call it off the main thread. */
    fun loadIdleTimeout() {
        idleTimeoutMs = keys.state().idleTimeoutMinutes.coerceAtLeast(1) * 60_000L
    }

    /** Saves the idle timeout and applies it to this session. */
    fun setIdleTimeoutMinutes(minutes: Int) {
        require(minutes >= 1)
        keys.store().update { it.copy(idleTimeoutMinutes = minutes) }
        idleTimeoutMs = minutes * 60_000L
    }

    private class Open(val label: String, val source: VaultSource, val close: () -> Unit)

    private val sources = LinkedHashMap<String, Open>()
    private val servers = LinkedHashMap<String, RemoteServer>()
    private val _openIds = MutableStateFlow<Set<String>>(emptySet())
    private val _events = MutableSharedFlow<SessionEvent>(extraBufferCapacity = 16)
    private var lastTouch = clock()
    private var inBackground = false
    private var backgroundSince: Long? = null
    private var backgroundLockPaused = false

    /** Ids of the unlocked sources. */
    val openSourceIds: StateFlow<Set<String>> = _openIds
    val events: SharedFlow<SessionEvent> = _events.asSharedFlow()

    private var passwords: SavedPasswords? = null
    /** The Google Drive account for this unlocked session, built from the saved client and token. */
    private var driveAccount: Drive? = null
    private val _appLocked = MutableStateFlow(true)
    private val _notice = MutableStateFlow<String?>(null)

    /** True until the app-open authentication succeeds, and again after every [lockAll]. */
    val appLocked: StateFlow<Boolean> = _appLocked

    /** A one-time message for the UI after unlocking (saved passwords cleared). */
    val notice: StateFlow<String?> = _notice

    fun dismissNotice() { _notice.value = null }

    /**
     * The app-open authentication (one prompt). On success the saved passwords are held in memory
     * until [lockAll]. Returns false if the user cancelled. [vault] is a test hook.
     */
    suspend fun unlockApp(activity: FragmentActivity?, vault: KeyVault = keys): Boolean {
        vault.migrateLegacy()
        return when (val r = vault.unlockApp(activity)) {
            AppUnlock.Cancelled -> false
            is AppUnlock.Ok -> {
                synchronized(this) {
                    passwords?.wipe()
                    passwords = r.passwords
                    lastTouch = clock()
                }
                if (r.cleared) _notice.value = PASSWORDS_CLEARED
                _appLocked.value = false
                true
            }
        }
    }

    /** A copy of the saved password for [id] (see PasswordIds) that the caller must zero; null if none or locked. */
    @Synchronized fun savedPassword(id: String): CharArray? = passwords?.get(id)

    @Synchronized fun hasSavedPassword(id: String): Boolean = passwords?.contains(id) == true

    /** Saves (or replaces) the password for [id]. Writes the encrypted state file. No-op while locked. */
    @Synchronized fun savePassword(id: String, password: CharArray) { passwords?.put(id, password) }

    @Synchronized fun forgetPassword(id: String) { passwords?.remove(id) }

    @Synchronized fun forgetPasswords(match: (String) -> Boolean) { passwords?.removeIf(match) }

    /**
     * The signed-in Google Drive account, or null when Drive is not set up (no client ID in the
     * state file, or no saved client secret or refresh token). Reads the state file: call it off the
     * main thread.
     */
    @Synchronized
    fun drive(): Drive? {
        driveAccount?.let { return it }
        val clientId = keys.state().driveClientId ?: return null
        val secret = passwords?.get(PasswordIds.DRIVE_SECRET) ?: return null
        val token = passwords?.get(PasswordIds.DRIVE_TOKEN)
        try {
            if (token == null) return null
            return Mobile.newDrive(clientId, String(secret), String(token)).also { driveAccount = it }
        } finally {
            secret.fill('\u0000')
            token?.fill('\u0000')
        }
    }

    /**
     * Keeps a freshly signed-in account: its client ID in the state file, the client secret and the
     * refresh token among the saved passwords (encrypted), and [d] for this session.
     */
    fun saveDrive(d: Drive, clientId: String, clientSecret: CharArray) {
        val token = d.refreshToken().toCharArray()
        try {
            keys.store().update { it.copy(driveClientId = clientId) }
            synchronized(this) {
                passwords?.put(PasswordIds.DRIVE_SECRET, clientSecret)
                passwords?.put(PasswordIds.DRIVE_TOKEN, token)
                driveAccount = d
            }
        } finally {
            token.fill('\u0000')
        }
    }

    /**
     * Signs out of Google Drive: locks the open Drive vaults, forgets the token and the client
     * secret, and the Drive vaults' saved passwords. The remembered Drive vaults stay listed.
     */
    fun forgetDrive() {
        closeRemoved({ it.startsWith(DRIVE_SOURCE_PREFIX) })
        synchronized(this) {
            driveAccount?.signOut()
            driveAccount = null
            passwords?.removeIf { it.startsWith(PasswordIds.DRIVE_PREFIX) }
        }
        keys.store().update { it.copy(driveClientId = null) }
    }

    @Synchronized
    fun registerSource(id: String, label: String, source: VaultSource, close: () -> Unit = {}) {
        sources[id] = Open(label, source, close)
        _openIds.value = sources.keys.toSet()
    }

    @Synchronized fun source(id: String): VaultSource? = sources[id]?.source

    @Synchronized fun label(id: String): String? = sources[id]?.label

    @Synchronized
    fun registerServer(server: RemoteServer) {
        servers.put(server.key, server)?.takeIf { it.api !== server.api }?.let {
            it.forgetAccess()
            it.api.close()
        }
    }

    @Synchronized fun server(key: String): RemoteServer? = servers[key]

    /**
     * Locks what a removed server or folder had open: the sources matching [sourceIds] (closing
     * their Go vaults) and, with [serverKey], that server's HTTP session.
     */
    fun closeRemoved(sourceIds: (String) -> Boolean, serverKey: String? = null) {
        val (closing, server) = synchronized(this) {
            val ids = sources.keys.filter(sourceIds)
            val closing = ids.map { id -> id to sources.remove(id)!! }
            _openIds.value = sources.keys.toSet()
            closing to serverKey?.let { servers.remove(it) }
        }
        for ((_, open) in closing) runCatching { open.close() }
        server?.let(::logoutAndClose)
        if (closing.isNotEmpty()) clearImageCache()
        for ((id, _) in closing) _events.tryEmit(SessionEvent.SourceLocked(id))
    }

    /**
     * A source found its vault locked (401, or its Go vault was closed). Drops it, evicts decrypted
     * thumbnails from the memory cache, and tells the UI to go back to unlock.
     */
    fun reportLocked(id: String) {
        synchronized(this) {
            sources.remove(id)
            _openIds.value = sources.keys.toSet()
        }
        clearImageCache()
        _events.tryEmit(SessionEvent.SourceLocked(id))
    }

    fun touch() = synchronized(this) { lastTouch = clock() }

    /** Time left before the idle auto-lock fires, for the "locks in m:ss" countdown. */
    fun idleRemainingMs(): Long = synchronized(this) { maxOf(0L, lastTouch + idleTimeoutMs - clock()) }

    fun onBackground() = synchronized(this) {
        inBackground = true
        if (backgroundLockPaused) {
            // An app-launched picker is in front: no 1 minute background lock, but the idle
            // timer still applies, and a frozen process could not tick, so wake at its deadline.
            alarm.schedule(maxOf(0L, lastTouch + idleTimeoutMs - clock()))
        } else {
            backgroundSince = clock()
            alarm.schedule(backgroundTimeoutMs)
        }
    }

    fun onForeground() {
        tick()
        synchronized(this) {
            inBackground = false
            backgroundSince = null
            lastTouch = clock()
        }
        alarm.cancel()
    }

    /**
     * Call right before launching a system picker (photo picker, folder picker) whose result the
     * app needs: leaving for it is not "backgrounded", so the 1 minute background lock is paused
     * until [resumeBackgroundLock]. The idle timeout still applies.
     */
    fun pauseBackgroundLock() = synchronized(this) { backgroundLockPaused = true }

    /** Call when the picker result (or cancellation) arrives. */
    fun resumeBackgroundLock() = synchronized(this) {
        backgroundLockPaused = false
        if (inBackground && backgroundSince == null) {
            backgroundSince = clock()
            alarm.schedule(backgroundTimeoutMs)
        }
    }

    /** The [LockAlarm] fired: the process was backgrounded past a deadline (and may have been frozen). */
    fun onAlarm() {
        val lockNow = synchronized(this) { inBackground && !backgroundLockPaused && backgroundSince != null }
        if (lockNow) lockAll() else tick()
    }

    /** Locks if the idle or background deadline has passed and the app or anything in it is unlocked. */
    fun tick() {
        val now = clock()
        val due = synchronized(this) {
            val bg = backgroundSince.takeUnless { backgroundLockPaused }
            val expired = now - lastTouch >= idleTimeoutMs || (bg != null && now - bg >= backgroundTimeoutMs)
            expired && (passwords != null || sources.isNotEmpty() || servers.isNotEmpty() || local.hasOpen())
        }
        if (due) lockAll()
    }

    /**
     * Closes Go vaults and HTTP sessions, clears the thumbnail memory cache, drops every source,
     * zeroes the saved passwords held in memory and shows the app lock again.
     */
    fun lockAll() {
        val closing = synchronized(this) {
            passwords?.wipe()
            passwords = null
            _appLocked.value = true
            sources.clear()
            _openIds.value = emptySet()
            servers.values.toList().also { servers.clear() }
        }
        local.closeAll()
        // The Drive client holds an access token in memory; the next session builds a new one.
        synchronized(this) {
            driveAccount?.signOut()
            driveAccount = null
        }
        closing.forEach(::logoutAndClose)
        clearImageCache()
        // A copied image is decrypted content too; a paste after locking finds nothing.
        ClipProvider.clear()
        _events.tryEmit(SessionEvent.AllLocked)
    }

    private fun logoutAndClose(s: RemoteServer) {
        s.forgetAccess()
        scope.launch {
            try {
                withTimeout(LOGOUT_TIMEOUT_MS) {
                    if (s.mode == ServerMode.CLIENT_DECRYPT) s.client.logout() else s.api.logout()
                }
            } catch (_: Exception) {
                // best effort: the cookie is dropped by close() either way
            } finally {
                s.api.close()
            }
        }
    }

    companion object {
        const val IDLE_TIMEOUT_MS = 5 * 60_000L
        /** Choices offered for the idle timeout, in minutes. */
        val IDLE_TIMEOUT_CHOICES = listOf(1, 2, 5, 10, 15, 30)
        const val BACKGROUND_TIMEOUT_MS = 60_000L
        /** Session ids of Drive vaults start with this. */
        const val DRIVE_SOURCE_PREFIX = "drive-"
        private const val LOGOUT_TIMEOUT_MS = 3_000L
        const val PASSWORDS_CLEARED =
            "Your fingerprints or screen lock changed, so saved passwords were cleared. Enter each password once again."
    }
}
