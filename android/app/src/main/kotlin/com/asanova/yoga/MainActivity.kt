package com.asanova.yoga

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.net.Uri
import android.provider.Settings
import android.telephony.TelephonyManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/** "asanova/market": device id (Android ID), SIM/network country and installed UPI apps. */
class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "asanova/market").setMethodCallHandler { call, result ->
            when (call.method) {
                "info" -> {
                    val tm = getSystemService(TELEPHONY_SERVICE) as? TelephonyManager
                    result.success(mapOf(
                        "deviceId" to (Settings.Secure.getString(contentResolver, Settings.Secure.ANDROID_ID) ?: ""),
                        "simCountry" to (tm?.simCountryIso ?: ""),
                        "networkCountry" to (tm?.networkCountryIso ?: ""),
                    ))
                }
                "upiApps" -> {
                    // Some apps require BROWSABLE or a populated pay URI; merge all valid handlers.
                    // Discovery only: never launch these probes or create a payment here.
                    // The real link is an Autopay mandate, so mandate handlers are probed as well as pay handlers.
                    val q = "?pa=discovery%40upi&pn=Asanova&am=1.00&cu=INR"
                    val uris = listOf("upi://pay", "upi://pay$q", "upi://mandate", "upi://mandate$q")
                    val probes = uris.flatMap { uri ->
                        listOf(Intent(Intent.ACTION_VIEW, Uri.parse(uri)),
                            Intent(Intent.ACTION_VIEW, Uri.parse(uri)).addCategory(Intent.CATEGORY_BROWSABLE))
                    }
                    val priority = listOf("com.phonepe.app", "com.google.android.apps.nbu.paisa.user",
                        "net.one97.paytm", "in.org.npci.upiapp", "in.amazon.mShop.android.shopping",
                        "com.dreamplug.androidapp", "com.mobikwik_new", "com.naviapp", "money.super.payments",
                        "com.freecharge.android")
                    // Dedicated payment apps are listed whenever they are installed: some hide their
                    // UPI handler from discovery, and openUpi falls back to the system chooser.
                    val payApps = priority - "in.amazon.mShop.android.shopping"
                    @Suppress("DEPRECATION")
                    val handlers = probes.flatMap { packageManager.queryIntentActivities(it, 0) } +
                        priority.flatMap { pkg -> probes.flatMap {
                            packageManager.queryIntentActivities(Intent(it).setPackage(pkg), 0)
                        } }
                    val installed = payApps.mapNotNull { pkg ->
                        try { packageManager.getApplicationInfo(pkg, 0) } catch (_: Exception) { null }
                    }.filter { it.enabled }
                    val apps = (handlers.map { it.activityInfo.applicationInfo } + installed)
                        .distinctBy { it.packageName }.map {
                        mapOf(
                            "package" to it.packageName,
                            "name" to packageManager.getApplicationLabel(it).toString(),
                            "icon" to iconPng(packageManager.getApplicationIcon(it)),
                        )
                    }
                    result.success(apps)
                }
                "openUpi" -> {
                    val url = call.argument<String>("url") ?: ""
                    val pkg = call.argument<String>("package")
                    try {
                        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
                        // "Other UPI app" (no package) and a picked app that refuses the link both
                        // open Android's own chooser, which lists every UPI app on the phone.
                        val chooser = Intent.createChooser(Intent(Intent.ACTION_VIEW, Uri.parse(url)), null)
                        // Plain startActivity, never ForResult: build 38 waited for a result and some UPI
                        // apps then closed Asanova along with themselves on cancel/back. The paywall
                        // checks the server when Asanova comes back to the foreground instead.
                        if (!url.startsWith("upi:")) startActivity(intent)
                        else if (pkg.isNullOrEmpty()) startActivity(chooser)
                        else try { startActivity(intent.setPackage(pkg)) } catch (_: Exception) { startActivity(chooser) }
                        result.success("opened")
                    } catch (e: Exception) {
                        result.success(null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    /** The app's real launcher icon as a 96px PNG, so the paywall shows Google Pay/PhonePe logos. */
    private fun iconPng(d: Drawable): ByteArray? = try {
        val bmp = Bitmap.createBitmap(96, 96, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)
        d.setBounds(0, 0, 96, 96)
        d.draw(c)
        java.io.ByteArrayOutputStream().also { bmp.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    } catch (_: Exception) { null }
}
