package com.example.pacer

import android.app.Activity
import android.os.Bundle
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

/**
 * Displayed when the user taps "Privacy policy" from Android Health Connect's
 * system permission sheet (`ACTION_SHOW_PERMISSIONS_RATIONALE` /
 * `VIEW_PERMISSION_USAGE`).
 */
class PermissionsRationaleActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val pad = (24 * resources.displayMetrics.density).toInt()
        val scroll = ScrollView(this)
        val container = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad, pad, pad)
        }

        val title = TextView(this).apply {
            text = "Pacer — Health Connect Privacy"
            textSize = 20f
            setTypeface(typeface, android.graphics.Typeface.BOLD)
        }

        val body = TextView(this).apply {
            text = """
Pacer requests access to Health Connect so you can sync running, walking, jogging, and cycling workouts between your smartwatch and Pacer:

• Exercise sessions, distance, steps, and heart rate are imported into your workout history and counted toward your personal stats, streaks, and joined challenges.
• Exercise routes stay strictly private to your own account — coaches and teammates never see your GPS map points.
• Workouts you record inside Pacer can optionally be saved back to Health Connect when Auto-Export is enabled.
• Pacer never sells your health data or uses it for advertising. You can revoke permissions anytime inside Health Connect or Android Settings.

---

Pacer meminta akses Health Connect untuk menyinkronkan latihan lari, jalan kaki, joging, dan bersepeda antara smartwatch Anda dan Pacer:

• Sesi latihan, jarak, langkah, dan detak jantung diimpor ke riwayat latihan untuk statistik, streak, dan tantangan Anda.
• Rute peta GPS tetap bersifat privat untuk akun Anda sendiri — coach maupun rekan tim tidak dapat melihat rute GPS Anda.
• Anda dapat mencabut izin kapan saja melalui pengaturan Health Connect.
            """.trimIndent()
            textSize = 14f
            setPadding(0, pad / 2, 0, pad)
        }

        val closeBtn = Button(this).apply {
            text = "Close / Tutup"
            setOnClickListener { finish() }
        }

        container.addView(title)
        container.addView(body)
        container.addView(closeBtn)
        scroll.addView(container)
        setContentView(scroll)
    }
}
