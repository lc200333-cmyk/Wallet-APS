package com.lc200333cmyk.walletaps

import android.app.Activity
import android.app.DownloadManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.view.DragEvent
import android.view.ViewGroup
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val channelName = "wallet_aps/spb_wallet"
    private val attachmentDropChannelName = "wallet_aps/android_attachment_drop"
    private val clipboardImageChannelName = "wallet_aps/window"
    private val openRequestCode = 7401
    private val createRequestCode = 7402
    private var pendingPickResult: MethodChannel.Result? = null
    private var pendingCreateResult: MethodChannel.Result? = null
    private val newlyCreatedWalletUris = java.util.Collections.synchronizedSet(mutableSetOf<String>())
    private var walletChannel: MethodChannel? = null
    private var attachmentDropChannel: MethodChannel? = null
    private var clipboardImageChannel: MethodChannel? = null
    private var attachmentDropEnabled = false
    private var launchWalletConsumed = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val privateDirectories = buildList {
            add(filesDir)
            add(cacheDir)
            add(noBackupFilesDir)
            add(codeCacheDir)
            externalCacheDir?.let(::add)
            getExternalFilesDirs(null).filterNotNull().forEach(::add)
        }
        privateDirectories.forEach { directory ->
            runCatching {
                directory.mkdirs()
                File(directory, ".nomedia").apply {
                    if (!exists()) createNewFile()
                }
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        walletChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        walletChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "openExternalUri" -> {
                    // Card fields open web sites (also WhatsApp and Telegram
                    // links), e-mail and phone addresses; nothing else is
                    // started. "chooser" lists every program for the address.
                    val uri = Uri.parse(call.argument<String>("uri") ?: "")
                    val intent = when (uri.scheme?.lowercase()) {
                        "http", "https" -> Intent(Intent.ACTION_VIEW, uri)
                        "mailto", "sms" -> Intent(Intent.ACTION_SENDTO, uri)
                        "tel" -> Intent(Intent.ACTION_DIAL, uri)
                        else -> null
                    }
                    if (intent == null) {
                        result.error("unsupported_uri", "Only web, mail and phone addresses open", null)
                    } else {
                        try {
                            if (call.argument<Boolean>("chooser") == true) {
                                startActivity(Intent.createChooser(intent, null))
                            } else {
                                startActivity(intent)
                            }
                            result.success(null)
                        } catch (error: ActivityNotFoundException) {
                            result.error("no_handler", "No browser or mail client", null)
                        }
                    }
                }
                "pickSpbWallet" -> pickSpbWallet(result)
                "getLaunchWallet" -> {
                    if (launchWalletConsumed) {
                        result.success(null)
                    } else {
                        launchWalletConsumed = true
                        val launchIntent = intent
                        WALLET_IO_EXECUTOR.execute {
                            val wallet = walletFromViewIntent(launchIntent)
                            runOnUiThread { result.success(wallet) }
                        }
                    }
                }
                "createSpbWalletDocument" -> {
                    val displayName = call.argument<String>("displayName") ?: "wallet.swl"
                    createSpbWalletDocument(displayName, result)
                }
                "copySpbWallet" -> {
                    val uri = call.argument<String>("uri")
                    val displayName = call.argument<String>("displayName")
                    if (uri == null) {
                        result.error("bad_args", "Missing uri", null)
                    } else {
                        copySpbWallet(Uri.parse(uri), displayName, result)
                    }
                }
                "getVaultSourceStatus" -> {
                    val uri = call.argument<String>("uri")
                    if (uri == null) {
                        result.success(null)
                    } else {
                        WALLET_STATUS_EXECUTOR.execute {
                            val status = runCatching { vaultSourceStatus(Uri.parse(uri)) }.getOrNull()
                            runOnUiThread { result.success(status) }
                        }
                    }
                }
                "writeSpbWallet" -> {
                    val uri = call.argument<String>("uri")
                    val localPath = call.argument<String>("localPath")
                    if (uri == null || localPath == null) {
                        result.error("bad_args", "Missing uri or localPath", null)
                    } else {
                        writeSpbWallet(uri, localPath, result)
                    }
                }
                "openFile" -> {
                    val path = call.argument<String>("path")
                    val mimeType = call.argument<String>("mimeType") ?: "*/*"
                    if (path == null) {
                        result.error("bad_args", "Missing path", null)
                    } else {
                        openFile(path, mimeType, result)
                    }
                }
                "shareFile" -> {
                    val path = call.argument<String>("path")
                    val mimeType = call.argument<String>("mimeType") ?: "*/*"
                    if (path == null) {
                        result.error("bad_args", "Missing path", null)
                    } else {
                        shareFile(path, mimeType, result)
                    }
                }
                "downloadUpdate" -> {
                    val url = call.argument<String>("url")
                    val fileName = call.argument<String>("fileName")
                    val mimeType = call.argument<String>("mimeType")
                    if (url == null || fileName == null || mimeType == null) {
                        result.error("bad_args", "Missing update download arguments", null)
                    } else {
                        downloadUpdate(url, fileName, mimeType, result)
                    }
                }
                else -> result.notImplemented()
            }
        }
        attachmentDropChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            attachmentDropChannelName
        )
        attachmentDropChannel!!.setMethodCallHandler { call, result ->
            if (call.method == "setEnabled") {
                attachmentDropEnabled = call.arguments as? Boolean ?: false
                result.success(null)
            } else {
                result.notImplemented()
            }
        }
        clipboardImageChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            clipboardImageChannelName
        )
        clipboardImageChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "readClipboardImage" -> result.success(readClipboardImage())
                "writeClipboardImage" -> {
                    val bytes = call.arguments as? ByteArray
                    if (bytes == null || bytes.isEmpty()) {
                        result.error("invalid_args", "Expected image byte data", null)
                    } else {
                        writeClipboardImage(bytes, result)
                    }
                }
                else -> result.notImplemented()
            }
        }
        cacheDir.listFiles()
            ?.filter { it.name.startsWith("card_drop_") }
            ?.forEach { it.delete() }
        installAttachmentDropListener()
    }

    private fun readClipboardImage(): ByteArray? {
        val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = clipboard.primaryClip ?: return null
        for (index in 0 until clip.itemCount) {
            val item = clip.getItemAt(index) ?: continue
            val uri = item.uri ?: item.intent?.data ?: item.text
                ?.toString()
                ?.takeIf { it.startsWith("content://") || it.startsWith("file://") }
                ?.let(Uri::parse)
                ?: continue
            try {
                contentResolver.openInputStream(uri).use { input ->
                    if (input != null) {
                        val bytes = input.readBytes()
                        if (bytes.isNotEmpty()) return bytes
                    }
                }
            } catch (_: Throwable) {
                // Try the next clipboard item. Dart validates the image format.
            }
        }
        return null
    }

    private fun writeClipboardImage(bytes: ByteArray, result: MethodChannel.Result) {
        try {
            val directory = File(cacheDir, "wallet_aps_clipboard")
            directory.deleteRecursively()
            if (!directory.mkdirs() && !directory.isDirectory) {
                error("Could not create clipboard directory")
            }
            File(directory, ".nomedia").createNewFile()
            val file = File(directory, "image.png")
            FileOutputStream(file).use { output ->
                output.write(bytes)
                output.fd.sync()
            }
            val uri = FileProvider.getUriForFile(
                this,
                "${applicationContext.packageName}.fileprovider",
                file
            )
            val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            clipboard.setPrimaryClip(
                ClipData.newUri(contentResolver, "Wallet APS image", uri)
            )
            result.success(true)
        } catch (error: Throwable) {
            result.error("clipboard_error", error.message, null)
        }
    }

    private fun installAttachmentDropListener() {
        val content = findViewById<ViewGroup>(android.R.id.content) ?: return
        content.setOnDragListener { _, event ->
            if (!attachmentDropEnabled) return@setOnDragListener false
            when (event.action) {
                DragEvent.ACTION_DRAG_ENTERED -> sendAttachmentDragPosition("dragEntered", event)
                DragEvent.ACTION_DRAG_LOCATION -> sendAttachmentDragPosition("dragUpdated", event)
                DragEvent.ACTION_DRAG_EXITED -> sendAttachmentDragPosition("dragExited", event)
                DragEvent.ACTION_DROP -> cacheDroppedAttachments(event)
            }
            true
        }
    }

    private fun sendAttachmentDragPosition(method: String, event: DragEvent) {
        attachmentDropChannel?.invokeMethod(
            method,
            mapOf("x" to event.x.toDouble(), "y" to event.y.toDouble())
        )
    }

    private fun cacheDroppedAttachments(event: DragEvent) {
        val permission = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            requestDragAndDropPermissions(event)
        } else {
            null
        }
        val cached = mutableListOf<Map<String, String>>()
        try {
            for (index in 0 until event.clipData.itemCount) {
                val uri = event.clipData.getItemAt(index)?.uri ?: continue
                val name = displayName(uri)
                val safeName = name
                    .replace(Regex("[^\\p{L}\\p{N}._ -]"), "_")
                    .take(120)
                    .ifBlank { "attachment" }
                val target = File(
                    cacheDir,
                    "card_drop_${System.nanoTime()}_${index}_$safeName"
                )
                try {
                    contentResolver.openInputStream(uri).use { input ->
                        if (input == null) return@use
                        FileOutputStream(target).use { output -> input.copyTo(output) }
                    }
                    if (target.isFile && target.length() > 0L) {
                        cached.add(mapOf("path" to target.absolutePath, "name" to name))
                    } else {
                        target.delete()
                    }
                } catch (_: Throwable) {
                    target.delete()
                }
            }
            attachmentDropChannel?.invokeMethod(
                "drop",
                mapOf(
                    "x" to event.x.toDouble(),
                    "y" to event.y.toDouble(),
                    "files" to cached
                )
            )
        } finally {
            permission?.release()
        }
    }

    private fun pickSpbWallet(result: MethodChannel.Result) {
        if (pendingPickResult != null) {
            result.error("busy", "SPB Wallet picker is already open", null)
            return
        }
        pendingPickResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, false)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        startActivityForResult(
            Intent.createChooser(intent, "Выберите файловый менеджер"),
            openRequestCode
        )
    }

    private fun createSpbWalletDocument(displayName: String, result: MethodChannel.Result) {
        if (pendingCreateResult != null) {
            result.error("busy", "SPB Wallet creator is already open", null)
            return
        }
        pendingCreateResult = result
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/octet-stream"
            putExtra(Intent.EXTRA_TITLE, displayName)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        startActivityForResult(
            Intent.createChooser(intent, "Выберите файловый менеджер для сохранения"),
            createRequestCode
        )
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == createRequestCode) {
            val result = pendingCreateResult
            pendingCreateResult = null
            if (result == null) return
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                result.success(null)
                return
            }
            val uri = data.data!!
            newlyCreatedWalletUris.add(uri.toString())
            val flags = data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            val persisted = persistUriPermission(uri, flags)
            val name = displayName(uri)
            result.success(mapOf(
                "uri" to uri.toString(),
                "displayName" to name,
                "displayPath" to displayPath(uri, name),
                "writable" to uriWritable(uri, flags),
                "persisted" to persisted
            ))
            return
        }
        if (requestCode != openRequestCode) return
        val result = pendingPickResult
        pendingPickResult = null
        if (result == null) return
        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            result.success(null)
            return
        }
        val uri = data.data!!
        val flags = data.flags and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        val persisted = persistUriPermission(uri, flags)
        copySpbWallet(uri, null, result, uriWritable(uri, flags), persisted)
    }

    private fun persistUriPermission(uri: Uri, flags: Int): Boolean {
        return try {
            contentResolver.takePersistableUriPermission(uri, flags)
            true
        } catch (_: SecurityException) {
            false
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        WALLET_IO_EXECUTOR.execute {
            val wallet = walletFromViewIntent(intent) ?: return@execute
            runOnUiThread { walletChannel?.invokeMethod("openWallet", wallet) }
        }
    }

    private fun walletFromViewIntent(intent: Intent?): Map<String, Any?>? {
        if (intent?.action != Intent.ACTION_VIEW) return null
        val uri = intent.data ?: return null
        return try {
            val name = displayName(uri)
            if (!name.lowercase().endsWith(".swl") &&
                intent.type != "application/x-spb-wallet" &&
                intent.type != "application/vnd.spb.wallet") {
                return null
            }
            val flags = intent.flags and
                (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            val persisted = persistUriPermission(uri, flags)
            copySpbWalletData(uri, name, uriWritable(uri, flags), persisted)
        } catch (_: Throwable) {
            null
        }
    }

    private fun uriWritable(uri: Uri, grantedFlags: Int = 0): Boolean {
        if (uri.scheme == "file") return true
        if (grantedFlags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION != 0) return true
        return contentResolver.persistedUriPermissions.any {
            it.uri == uri && it.isWritePermission
        }
    }

    private fun copySpbWallet(
        uri: Uri,
        knownDisplayName: String?,
        result: MethodChannel.Result,
        writable: Boolean = uriWritable(uri),
        persisted: Boolean = contentResolver.persistedUriPermissions.any { it.uri == uri }
    ) {
        WALLET_IO_EXECUTOR.execute {
            try {
                val wallet = copySpbWalletData(uri, knownDisplayName, writable, persisted)
                runOnUiThread { result.success(wallet) }
            } catch (error: Throwable) {
                runOnUiThread { result.error("copy_failed", error.message, null) }
            }
        }
    }

    private fun copySpbWalletData(
        uri: Uri,
        knownDisplayName: String? = null,
        writable: Boolean = uriWritable(uri),
        persisted: Boolean = contentResolver.persistedUriPermissions.any { it.uri == uri }
    ): Map<String, Any?> {
        val displayName = knownDisplayName?.takeIf { it.isNotBlank() } ?: displayName(uri)
        val safeDisplayName = safeWalletName(displayName)
        val local = File(cacheDir, "spbwallet_${System.currentTimeMillis()}_$safeDisplayName")
        contentResolver.openInputStream(uri).use { input ->
            FileOutputStream(local).use { output ->
                if (input == null) error("Cannot open selected SPB Wallet file")
                input.copyTo(output)
                output.fd.sync()
            }
        }
        var recovered = false
        var workingCopy = local
        if (!isValidWalletFile(local)) {
            local.delete()
            val recovery = findRecoveryWallet(uri, displayName)
                ?: error("Selected SPB Wallet file is empty or damaged")
            FileOutputStream(local).use { output ->
                recovery.inputStream().use { input -> input.copyTo(output) }
                output.fd.sync()
            }
            if (!isValidWalletFile(local)) {
                local.delete()
                error("Cannot create a valid working copy from recovery")
            }
            workingCopy = local
            recovered = true
        }
        val sourceLastModified = lastModified(uri)
        if (!recovered && sourceLastModified > 0L) {
            workingCopy.setLastModified(sourceLastModified)
        }
        return mapOf(
            "uri" to uri.toString(),
            "localPath" to workingCopy.absolutePath,
            "displayName" to displayName,
            "displayPath" to displayPath(uri, displayName),
            "writable" to writable,
            "persisted" to persisted,
            "recovered" to recovered
        )
    }

    private fun writeSpbWallet(uriText: String, localPath: String, result: MethodChannel.Result) {
        try {
            WALLET_IO_EXECUTOR.execute {
                try {
                    performSpbWalletWrite(uriText, localPath)
                    runOnUiThread { result.success(true) }
                } catch (error: Throwable) {
                    runOnUiThread { result.error("write_failed", error.message, null) }
                }
            }
        } catch (error: Throwable) {
            result.error("write_failed", error.message, null)
        }
    }

    private fun performSpbWalletWrite(uriText: String, localPath: String) {
        val uri = Uri.parse(uriText)
        val source = File(localPath)
        if (!isValidWalletFile(source)) {
            error("Local SPB Wallet working copy is empty or damaged")
        }

        createRecoveryWallet(source, uri, displayName(uri))
        val expected = digest(source)
        val originalSize = documentSize(uri)
            ?: runCatching { digest(uri).size }.getOrNull()
        // Back up existing documents before any write. Cloud streams may
        // truncate on open and cannot provide atomic filesystem replacement.
        // ACTION_CREATE_DOCUMENT gives us a new document even when its size
        // is unknown or it cannot yet be reopened for reading.
        val newDocument = newlyCreatedWalletUris.contains(uriText)
        if (!newDocument && originalSize != 0L) {
            backupOriginalWallet(uri, originalSize)
        }
        val safeWriteError = runCatching {
            val descriptor = contentResolver.openFileDescriptor(uri, "rw")
                ?: error("Cannot open a seekable SPB Wallet file descriptor")
            ParcelFileDescriptor.AutoCloseOutputStream(descriptor).use { output ->
                output.channel.apply {
                    position(0L)
                    source.inputStream().use { input -> input.copyTo(output) }
                    truncate(expected.size)
                    force(true)
                }
            }
        }.exceptionOrNull()
        if (safeWriteError != null) {
            // Drive and other stream-only providers can reject "rw". Existing
            // data is now backed up, so a truncating stream is safe to attempt.
            try {
                WalletStreamWriter.write(source) { mode ->
                    contentResolver.openOutputStream(uri, mode)
                }
            } catch (streamError: Exception) {
                streamError.addSuppressed(safeWriteError)
                throw streamError
            }
        }

        // Some cloud providers expose the previous version briefly after
        // closing an upload stream. Never acknowledge a save until read-back
        // confirms the full new contents.
        var verificationError: Throwable? = null
        for (attempt in 0 until 5) {
            try {
                val actual = digest(uri)
                if (actual.size != expected.size || !actual.sha256.contentEquals(expected.sha256)) {
                    error("SPB Wallet write verification failed")
                }
                newlyCreatedWalletUris.remove(uriText)
                return
            } catch (error: Exception) {
                verificationError = error
                if (attempt < 4) Thread.sleep(150L shl attempt)
            }
        }
        throw verificationError ?: IllegalStateException("SPB Wallet write verification failed")
    }

    private fun backupOriginalWallet(uri: Uri, originalSize: Long?) {
        // Keep old cloud bytes separate from current recovery copies: recovery
        // must prefer the user's latest working copy, not this older version.
        val directory = File(recoveryDirectory(), "Originals").apply {
            if (!isDirectory && !mkdirs()) error("Cannot create original wallet backup directory")
        }
        val suffix = "_${safeWalletName(displayName(uri))}"
        val key = recoveryKey(uri)
        val temporary = File(directory, ".${key}_${System.nanoTime()}.tmp")
        try {
            val input = contentResolver.openInputStream(uri)
                ?: error("Cannot back up original wallet; cloud file was not overwritten")
            input.use { source ->
                FileOutputStream(temporary).use { output ->
                    source.copyTo(output)
                    output.fd.sync()
                }
            }
            if (originalSize != null && originalSize >= 0L && temporary.length() != originalSize) {
                error("Original wallet size changed during backup; cloud file was not overwritten")
            }
            val backup = File(directory, "${key}_${System.currentTimeMillis()}_${System.nanoTime()}$suffix")
            if (!temporary.renameTo(backup)) error("Cannot finalize original wallet backup")
            directory.listFiles()
                ?.filter { it.isFile && it.name.startsWith("${key}_") && it.name.endsWith(suffix) }
                ?.sortedByDescending { it.lastModified() }
                ?.drop(RECOVERY_COPIES_PER_WALLET)
                ?.forEach { it.delete() }
        } finally {
            if (temporary.exists()) temporary.delete()
        }
    }

    private data class WalletDigest(val size: Long, val sha256: ByteArray)

    private fun digest(file: File): WalletDigest = file.inputStream().use { input ->
        digest(input)
    }

    private fun digest(uri: Uri): WalletDigest {
        val input = contentResolver.openInputStream(uri)
            ?: error("Cannot reopen SPB Wallet file for verification")
        return input.use(::digest)
    }

    private fun digest(input: java.io.InputStream): WalletDigest {
        val hash = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
        var size = 0L
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            if (count == 0) continue
            hash.update(buffer, 0, count)
            size += count
        }
        return WalletDigest(size, hash.digest())
    }

    private fun isValidWalletFile(file: File): Boolean {
        if (!file.isFile || file.length() < SQLITE_HEADER.size) return false
        return try {
            file.inputStream().use { input ->
                val header = ByteArray(SQLITE_HEADER.size)
                input.read(header) == header.size && header.contentEquals(SQLITE_HEADER)
            }
        } catch (_: Throwable) {
            false
        }
    }

    private fun createRecoveryWallet(source: File, uri: Uri, displayName: String) {
        val directory = recoveryDirectory().apply { mkdirs() }
        val safeName = safeWalletName(displayName)
        val recoveryKey = recoveryKey(uri)
        val temporary = File(
            directory,
            ".${recoveryKey}_${System.currentTimeMillis()}_${System.nanoTime()}_$safeName.tmp"
        )
        FileOutputStream(temporary).use { output ->
            source.inputStream().use { input -> input.copyTo(output) }
            output.fd.sync()
        }
        if (!isValidWalletFile(temporary)) {
            temporary.delete()
            error("Cannot create a valid SPB Wallet recovery copy")
        }
        val recovery = File(
            directory,
            "${recoveryKey}_${System.currentTimeMillis()}_${System.nanoTime()}_$safeName"
        )
        if (!temporary.renameTo(recovery)) {
            temporary.delete()
            error("Cannot finalize SPB Wallet recovery copy")
        }
        directory.listFiles()
            ?.filter {
                it.isFile &&
                    it.name.startsWith("${recoveryKey}_") &&
                    it.name.endsWith("_$safeName")
            }
            ?.sortedByDescending { it.lastModified() }
            ?.drop(RECOVERY_COPIES_PER_WALLET)
            ?.forEach { old -> old.delete() }
    }

    private fun findRecoveryWallet(uri: Uri, displayName: String): File? {
        val safeName = safeWalletName(displayName)
        val recoveryKey = recoveryKey(uri)
        val keyedRecovery = recoveryDirectory().listFiles()
            ?.asSequence()
            ?.filter {
                it.isFile &&
                    it.name.startsWith("${recoveryKey}_") &&
                    it.name.endsWith("_$safeName")
            }
            ?.filter(::isValidWalletFile)
            ?.maxByOrNull { it.lastModified() }
        if (keyedRecovery != null) return keyedRecovery

        val legacyCandidates = buildList {
            cacheDir.listFiles()?.filterTo(this) {
                it.isFile && it.name.endsWith("_$safeName")
            }
            File(filesDir, "Wallet APS").listFiles()?.filterTo(this) {
                it.isFile && it.name.endsWith("_$safeName")
            }
        }
        return legacyCandidates
            .asSequence()
            .filter(::isValidWalletFile)
            .maxByOrNull { it.lastModified() }
    }

    private fun recoveryDirectory(): File = File(filesDir, "Wallet APS/Recovery")

    private fun recoveryKey(uri: Uri): String = MessageDigest.getInstance("SHA-256")
        .digest(uri.toString().toByteArray(Charsets.UTF_8))
        .take(12)
        .joinToString("") { byte ->
            (byte.toInt() and 0xff).toString(16).padStart(2, '0')
        }

    private fun safeWalletName(displayName: String): String = displayName
        .replace(Regex("[\\\\/:*?\"<>|\\u0000-\\u001f]"), "_")
        .take(120)
        .ifBlank { "wallet.swl" }

    private fun documentSize(uri: Uri): Long? {
        if (uri.scheme == "file") return uri.path?.let { File(it).length() }
        return try {
            contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null).use { cursor ->
                if (cursor != null && cursor.moveToFirst()) {
                    val index = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (index >= 0 && !cursor.isNull(index)) cursor.getLong(index) else null
                } else {
                    null
                }
            }
        } catch (_: Throwable) {
            null
        }
    }

    companion object {
        private val SQLITE_HEADER = "SQLite format 3\u0000".toByteArray(Charsets.US_ASCII)
        private const val RECOVERY_COPIES_PER_WALLET = 5
        private val WALLET_IO_EXECUTOR = Executors.newSingleThreadExecutor()
        private val WALLET_STATUS_EXECUTOR = Executors.newSingleThreadExecutor()
    }

    private fun openFile(path: String, mimeType: String, result: MethodChannel.Result) {
        try {
            val file = File(path)
            if (!file.exists()) error("File does not exist")
            val uri = FileProvider.getUriForFile(this, "${applicationContext.packageName}.fileprovider", file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mimeType)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            result.success(true)
        } catch (error: ActivityNotFoundException) {
            result.error("no_viewer", "No application can open this file", null)
        } catch (error: Throwable) {
            result.error("open_failed", error.message, null)
        }
    }

    private fun shareFile(path: String, mimeType: String, result: MethodChannel.Result) {
        try {
            val file = File(path)
            if (!file.isFile || file.length() == 0L) error("File does not exist or is empty")
            val uri = FileProvider.getUriForFile(
                this,
                "${applicationContext.packageName}.fileprovider",
                file
            )
            val sendIntent = Intent(Intent.ACTION_SEND).apply {
                type = mimeType
                putExtra(Intent.EXTRA_STREAM, uri)
                clipData = ClipData.newRawUri(file.name, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(Intent.createChooser(sendIntent, "Поделиться"))
            result.success(true)
        } catch (error: ActivityNotFoundException) {
            result.error("no_share_target", "No application can receive this file", null)
        } catch (error: Throwable) {
            result.error("share_failed", error.message, null)
        }
    }

    private fun downloadUpdate(
        url: String,
        fileName: String,
        mimeType: String,
        result: MethodChannel.Result
    ) {
        try {
            val safeName = fileName
                .replace(Regex("[^\\p{L}\\p{N}._ -]"), "_")
                .take(120)
                .ifBlank { "Wallet-APS-update.apk" }
            val request = DownloadManager.Request(Uri.parse(url)).apply {
                setTitle(safeName)
                setDescription("Загрузка обновления Wallet APS")
                setMimeType(mimeType)
                setAllowedOverMetered(true)
                setAllowedOverRoaming(false)
                setNotificationVisibility(
                    DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED
                )
                setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, safeName)
            }
            val manager = getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
            result.success(manager.enqueue(request))
        } catch (error: Throwable) {
            result.error("download_failed", error.message, null)
        }
    }

    private fun displayName(uri: Uri): String {
        if (uri.scheme == "file") {
            return uri.path?.let { File(it).name } ?: "wallet.swl"
        }
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null).use { cursor ->
            if (cursor != null && cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0) return cursor.getString(index)
            }
        }
        return "wallet.swl"
    }

    private fun vaultSourceStatus(uri: Uri): Map<String, Any?>? {
        if (uri.scheme == "file") {
            val file = uri.path?.let(::File) ?: return null
            if (!file.isFile) return null
            return mapOf("modifiedAt" to file.lastModified(), "size" to file.length())
        }
        val columns = arrayOf(
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
            OpenableColumns.SIZE,
            DocumentsContract.Document.COLUMN_FLAGS
        )
        return contentResolver.query(uri, columns, null, null, null).use { cursor ->
            if (cursor == null || !cursor.moveToFirst()) return@use null
            fun read(column: String): Long? {
                val index = cursor.getColumnIndex(column)
                return if (index < 0 || cursor.isNull(index)) null else cursor.getLong(index)
            }
            val flags = read(DocumentsContract.Document.COLUMN_FLAGS)?.toInt() ?: 0
            val partial = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                (flags and DocumentsContract.Document.FLAG_PARTIAL) != 0
            mapOf(
                "modifiedAt" to read(DocumentsContract.Document.COLUMN_LAST_MODIFIED)?.takeIf { it > 0 },
                "size" to read(OpenableColumns.SIZE)?.takeIf { it >= 0 },
                "partial" to partial
            )
        }
    }

    private fun lastModified(uri: Uri): Long {
        try {
            contentResolver.query(
                uri,
                arrayOf(DocumentsContract.Document.COLUMN_LAST_MODIFIED),
                null,
                null,
                null
            ).use { cursor ->
                if (cursor != null && cursor.moveToFirst()) {
                    val index = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
                    if (index >= 0 && !cursor.isNull(index)) return cursor.getLong(index)
                }
            }
        } catch (_: Throwable) {}
        return 0L
    }

    private fun displayPath(uri: Uri, displayName: String): String {
        if (uri.scheme == "file") return uri.path ?: uri.toString()
        if (uri.authority == "com.android.providers.downloads.documents") {
            return "/storage/emulated/0/Download/$displayName"
        }
        return uri.toString()
    }
}
