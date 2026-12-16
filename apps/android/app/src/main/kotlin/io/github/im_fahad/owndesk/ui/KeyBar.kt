package io.github.im_fahad.owndesk.ui

import android.annotation.SuppressLint
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Typeface
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.HorizontalScrollView
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import io.github.im_fahad.owndesk.R
import io.github.im_fahad.owndesk.protocol.HeldModifiers
import io.github.im_fahad.owndesk.protocol.KeyPress
import io.github.im_fahad.owndesk.protocol.SpecialKeys

/**
 * The row above the keyboard in a screen session: what a phone keyboard lacks and a Mac needs. It
 * looks like the terminal's, with the Mac's own modifiers in it. A modifier tapped here applies to
 * the next key or character, so CMD and then C sends Command-C.
 */
@SuppressLint("ViewConstructor")
class KeyBar(
    context: Context,
    private val onKey: (KeyPress) -> Unit,
    onHide: () -> Unit,
) : LinearLayout(context) {
    private val held = HeldModifiers()
    private val modifierKeys = mutableMapOf<String, TextView>()

    init {
        orientation = HORIZONTAL
        setBackgroundColor(Theme.STATUS)
        // Between the keys is still the bar: a near miss must not click on the Mac underneath.
        isClickable = true

        val row = LinearLayout(context).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(4), 0, dp(4), 0)
        }
        fun add(view: View) = row.addView(view, LayoutParams(WRAP_CONTENT, MATCH_PARENT))
        fun addKeys(keys: List<SpecialKeys.Key>) = keys.forEach { key ->
            add(keyView(key.label, key.name) { onKey(KeyPress(key.code, takeModifiers())) })
        }
        addKeys(SpecialKeys.beforeModifiers)
        for (modifier in SpecialKeys.modifiers) {
            val view = keyView(modifier.label, "${modifier.name}, for the next key") {
                held.toggle(modifier.code)
                showHeld()
            }
            modifierKeys[modifier.code] = view
            add(view)
        }
        addKeys(SpecialKeys.afterModifiers)

        addView(HorizontalScrollView(context).apply {
            isHorizontalScrollBarEnabled = false
            addView(row, LayoutParams(WRAP_CONTENT, MATCH_PARENT))
        }, LayoutParams(0, MATCH_PARENT, 1f))

        // Outside the scrolling row, so closing the keyboard never means hunting for the key.
        addView(ImageView(context).apply {
            setImageResource(R.drawable.ic_keys)
            imageTintList = ColorStateList.valueOf(Theme.ACCENT)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            isClickable = true
            contentDescription = "Hide the keyboard"
            setOnClickListener { onHide() }
        }, LayoutParams(dp(48), MATCH_PARENT))
    }

    /** The modifiers that apply to the key being pressed now. They are let go of at once. */
    fun takeModifiers(): List<String> = held.take().also { showHeld() }

    fun clearModifiers() {
        held.clear()
        showHeld()
    }

    private fun showHeld() {
        for ((code, view) in modifierKeys) {
            view.setTextColor(if (held.isHeld(code)) Theme.ACCENT else Theme.TEXT)
            view.isSelected = held.isHeld(code)
        }
    }

    private fun keyView(label: String, name: String, action: () -> Unit): TextView = TextView(context).apply {
        text = label
        setTextColor(Theme.TEXT)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, Theme.UI_SECONDARY)
        typeface = Typeface.MONOSPACE
        gravity = Gravity.CENTER
        minWidth = dp(44)
        setPadding(dp(10), dp(6), dp(10), dp(6))
        isClickable = true
        contentDescription = name
        setOnClickListener { action() }
    }

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()
}
