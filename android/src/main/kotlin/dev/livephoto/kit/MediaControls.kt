package dev.livephoto.kit

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.widget.ImageButton
import android.widget.ImageView
import kotlin.math.roundToInt

internal object MediaControls {
    val accent = Color.rgb(104, 225, 186)
    val onAccent = Color.rgb(9, 37, 28)
    val surface = Color.argb(205, 31, 37, 39)

    fun dp(context: Context, value: Int) = (context.resources.displayMetrics.density * value).roundToInt()

    fun background(context: Context, color: Int, radius: Int) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dp(context, radius).toFloat()
    }

    fun actionBackground(context: Context, color: Int, radius: Int) =
        RippleDrawable(ColorStateList.valueOf(0x337F998F), background(context, color, radius), null)

    fun icon(context: Context, resource: Int, label: String, action: ImageButton.() -> Unit) = ImageButton(context).apply {
        setImageResource(resource)
        scaleType = ImageView.ScaleType.CENTER
        contentDescription = label
        background = actionBackground(context, surface, 24)
        setPadding(0, 0, 0, 0)
        isFocusable = true
        setOnClickListener { action() }
    }
}
