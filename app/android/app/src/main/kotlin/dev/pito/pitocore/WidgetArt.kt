package dev.pito.pitocore

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.os.Build
import android.text.TextPaint
import android.text.TextUtils
import android.text.format.DateFormat
import org.json.JSONObject
import java.util.Date
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

internal data class Look(val kind: String, val metric: String, val style: String)

private const val OLD = 300000L
private const val WHITE = 0xfff6f3f0.toInt()
private const val DIM = 0xffc9c7c4.toInt()
private const val INK = 0xff1b120b.toInt()
private const val AMBER = 0xffffd27a.toInt()
private const val GREEN = 0xffa9ecc8.toInt()

/** The light and the deep end of a colour, as in the app's own Hue. */
private class Tone(val light: Int, val deep: Int)

private val tones = mapOf(
    "cpu" to Tone(0xffffa552.toInt(), 0xffff6a00.toInt()), "ram" to Tone(0xff86c8ff.toInt(), 0xff4a9bff.toInt()),
    "disk" to Tone(0xff84ecd6.toInt(), 0xff1fb59c.toInt()), "temperature" to Tone(0xffffa3ba.toInt(), 0xffff5f8a.toInt()))
private val labels = mapOf("cpu" to "CPU", "ram" to "RAM", "disk" to "Disk", "temperature" to "Temperature")
private val red = Tone(0xffff9a8f.toInt(), 0xffff4d4f.toInt())
private val amber = Tone(0xffffe08a.toInt(), 0xffffb020.toInt())
private val grey = Tone(0xffd3d6dc.toInt(), 0xff8d929c.toInt())

private fun shade(color: Int, by: Float) = Color.argb(Color.alpha(color), (Color.red(color) * by).toInt(),
    (Color.green(color) * by).toInt(), (Color.blue(color) * by).toInt())

private fun fade(color: Int, alpha: Int) = Color.argb(alpha, Color.red(color), Color.green(color), Color.blue(color))

private fun wide(width: Int) = width >= 250
private fun tall(height: Int) = height >= 150

/** Draws a whole card into one picture, so every launcher shows the same letters and shapes. */
internal class WidgetArt(private val context: Context, private val words: (String) -> String) {
    private val fonts = "flutter_assets/assets/fonts/BeVietnamPro-"
    private fun face(name: String) = runCatching { Typeface.createFromAsset(context.assets, "$fonts$name.ttf") }
        .getOrDefault(Typeface.DEFAULT_BOLD)
    private val medium = face("Medium")
    private val semi = face("SemiBold")
    private val bold = face("Bold")

    fun paint(look: Look, row: JSONObject?, prompt: String, widthDp: Int, heightDp: Int, now: Long, busy: Boolean): Bitmap {
        val width = widthDp.coerceIn(60, 900)
        val height = heightDp.coerceIn(40, 900)
        // Launchers refuse a widget whose pictures are larger than the screen.
        val scale = min(context.resources.displayMetrics.density, sqrt(1200000f / (width * height)))
        val image = Bitmap.createBitmap((width * scale).toInt(), (height * scale).toInt(), Bitmap.Config.ARGB_8888)
        val canvas = Canvas(image)
        canvas.scale(scale, scale)
        Card(canvas, look, row, prompt, width.toFloat(), height.toFloat(), now, busy).draw()
        return image
    }

    fun refresh(widthDp: Int, heightDp: Int): RectF? =
        if (wide(widthDp) && tall(heightDp)) RectF(widthDp - 56f, 4f, widthDp.toFloat(), 56f) else null

    fun alert(look: Look, row: JSONObject?, widthDp: Int, heightDp: Int): RectF? = when {
        row == null || row.optInt("count", -1) <= 0 -> null
        look.kind == "alerts" -> RectF(0f, if (tall(heightDp)) 56f else 0f, widthDp.toFloat(), heightDp.toFloat())
        wide(widthDp) && tall(heightDp) -> RectF(0f, heightDp - 50f, widthDp.toFloat(), heightDp.toFloat())
        else -> RectF(widthDp - 72f, 0f, widthDp.toFloat(), 48f)
    }

    private inner class Card(val c: Canvas, val look: Look, val row: JSONObject?, val prompt: String,
                             val w: Float, val h: Float, val now: Long, val busy: Boolean) {
        private val wide = wide(w.toInt())
        private val tall = tall(h.toInt())
        private val rtl = words("rtl") == "1"
        private val offline = row != null && !row.optBoolean("online")
        private val old = row != null && now - row.optLong("time") > OLD
        private val muted = offline || old
        private val count = row?.optInt("count", -1) ?: -1
        private val name = row?.optString("name") ?: "PitoCORE"
        private val clock = row?.optLong("time")?.takeIf { it > 0 }?.let { stamp(it) } ?: ""
        private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
        private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND
        }

        private fun stamp(time: Long): String {
            val day = if (now - time > 86400000L) DateFormat.getDateFormat(context).format(Date(time)) + " " else ""
            return day + DateFormat.getTimeFormat(context).format(Date(time))
        }

        // Places are counted from the side where reading starts.
        private fun at(x: Float) = if (rtl) w - x else x
        private fun box(x: Float, y: Float, width: Float, height: Float) =
            if (rtl) RectF(w - x - width, y, w - x, y + height) else RectF(x, y, x + width, y + height)

        /** One line of text on a middle line. Returns its width. */
        private fun text(value: String, x: Float, middle: Float, size: Float, color: Int = WHITE, font: Typeface = semi,
                         room: Float = w, align: Int = 0, shadow: Boolean = false, least: Float = .8f): Float {
            val pen = TextPaint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG)
            pen.typeface = font
            pen.textSize = size
            pen.color = color
            if (shadow) pen.setShadowLayer(3f, 0f, 1f, 0x99000000.toInt())
            // Long words shrink a little before they are cut.
            while (pen.measureText(value) > room && pen.textSize > size * least) pen.textSize -= .5f
            val shown = TextUtils.ellipsize(value, pen, room, TextUtils.TruncateAt.END).toString()
            val length = pen.measureText(shown)
            val start = when (align) { 0 -> x; 1 -> x - length / 2; else -> x - length }
            val metrics = pen.fontMetrics
            c.drawText(shown, if (rtl) w - start - length else start, middle - (metrics.ascent + metrics.descent) / 2, pen)
            return length
        }

        /** One line, or two smaller ones when the words do not fit. */
        private fun title(value: String, x: Float, middle: Float, room: Float) {
            val pen = TextPaint().apply { typeface = medium; textSize = 13.5f }
            if (pen.measureText(value) * .85f <= room) {
                text(value, x, middle, 13.5f, font = medium, room = room)
                return
            }
            pen.textSize = 11.5f
            // The most even break; a language without spaces breaks where the line is full.
            val cut = value.indices.filter { value[it] == ' ' }.minByOrNull {
                max(pen.measureText(value, 0, it), pen.measureText(value, it + 1, value.length))
            } ?: pen.breakText(value, true, room, null)
            text(value.take(cut), x, middle - 7.5f, 11.5f, font = medium, room = room)
            text(value.drop(cut).trim(), x, middle + 7.5f, 11.5f, font = medium, room = room)
        }

        /** A number with a smaller unit. Digits always read from left to right. */
        private fun number(metric: String, value: Int, x: Float, middle: Float, size: Float, align: Int = 0,
                           shadow: Boolean = false): Float {
            val pen = TextPaint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG)
            pen.typeface = bold
            pen.color = if (muted) DIM else WHITE
            if (shadow) pen.setShadowLayer(3f, 0f, 1f, 0xaa000000.toInt())
            val unit = if (metric == "temperature") "°" else "%"
            pen.textSize = size
            val digits = pen.measureText("$value")
            pen.textSize = size * .6f
            val length = digits + pen.measureText(unit)
            val start = when (align) { 0 -> x; 1 -> x - length / 2; else -> x - length }
            val left = if (rtl) w - start - length else start
            pen.textSize = size
            val metrics = pen.fontMetrics
            val base = middle - (metrics.ascent + metrics.descent) / 2
            c.drawText("$value", left, base, pen)
            pen.textSize = size * .6f
            pen.alpha = 215
            c.drawText(unit, left + digits, base, pen)
            return length
        }

        private fun value(metric: String) = if (row == null || row.isNull(metric)) null else row.getInt(metric)

        private fun tone(metric: String, value: Int): Tone {
            val limit = if (metric == "temperature") 75 else 80
            return when {
                muted -> grey
                value >= limit + 10 -> red
                value >= limit -> amber
                else -> tones.getValue(metric)
            }
        }

        private fun gradient(area: RectF, tone: Tone, by: Float = 1f) =
            LinearGradient(area.left, area.bottom, area.right, area.top, shade(tone.deep, by), shade(tone.light, by), Shader.TileMode.CLAMP)

        /** Simple line icons on a 24 by 24 field, as in the app. */
        private fun icon(name: String, cx: Float, cy: Float, size: Float, color: Int, weight: Float = 2.1f) {
            line.shader = null
            line.color = color
            line.strokeWidth = weight
            c.save()
            c.translate(cx - size / 2, cy - size / 2)
            c.scale(size / 24, size / 24)
            fun lines(vararg points: Float) = c.drawLines(points, line)
            when (name) {
                "cpu" -> {
                    c.drawRect(7f, 7f, 17f, 17f, line)
                    for (p in listOf(9.5f, 14.5f)) lines(p, 3f, p, 7f, p, 17f, p, 21f, 3f, p, 7f, p, 17f, p, 21f, p)
                }
                "ram" -> {
                    c.drawRect(3f, 7f, 21f, 16f, line)
                    for (p in listOf(7.5f, 12f, 16.5f)) lines(p, 10f, p, 13f, p, 16f, p, 19f)
                }
                "disk" -> {
                    c.drawOval(4f, 3f, 20f, 9f, line)
                    lines(4f, 6f, 4f, 18f, 20f, 6f, 20f, 18f)
                    c.drawArc(4f, 9f, 20f, 15f, 0f, 180f, false, line)
                    c.drawArc(4f, 15f, 20f, 21f, 0f, 180f, false, line)
                }
                "temperature" -> {
                    c.drawArc(10f, 3f, 14f, 7f, 180f, 180f, false, line)
                    lines(10f, 5f, 10f, 13.5f, 14f, 5f, 14f, 13.5f, 12f, 10f, 12f, 17f)
                    c.drawArc(7.5f, 12.5f, 16.5f, 21.5f, -60f, 300f, false, line)
                }
                "server" -> {
                    c.drawRect(4f, 4f, 20f, 11f, line)
                    c.drawRect(4f, 13f, 20f, 20f, line)
                    lines(8f, 7.5f, 8.1f, 7.5f, 8f, 16.5f, 8.1f, 16.5f)
                }
                "check" -> lines(5f, 12.5f, 9.5f, 17f, 9.5f, 17f, 19f, 7.5f)
                "refresh" -> {
                    c.drawArc(4f, 4f, 20f, 20f, 0f, 315f, false, line)
                    lines(20f, 3f, 20f, 8f, 20f, 8f, 15f, 8f)
                }
                else -> {
                    val shape = Path().apply { moveTo(12f, 4f); lineTo(2.5f, 20f); lineTo(21.5f, 20f); close() }
                    c.drawPath(shape, line)
                    lines(12f, 10f, 12f, 14.5f, 12f, 17.3f, 12f, 17.4f)
                }
            }
            c.restore()
        }

        private fun bubble(name: String, cx: Float, cy: Float, size: Float, tone: Tone) {
            val area = RectF(at(cx) - size / 2, cy - size / 2, at(cx) + size / 2, cy + size / 2)
            fill.color = Color.WHITE
            fill.shader = gradient(area, tone)
            c.drawOval(area, fill)
            fill.shader = null
            icon(name, at(cx), cy, size * .54f, INK)
        }

        private fun machineTone(): Tone {
            val color = if (muted || row == null) grey.light else row.optInt("color", WHITE)
            return Tone(color, shade(color, .76f))
        }

        private fun ground() {
            val area = RectF(0f, 0f, w, h)
            val radius = min(if (Build.VERSION.SDK_INT >= 31) context.resources.getDimension(
                android.R.dimen.system_app_widget_background_radius) / context.resources.displayMetrics.density else 24f, h / 2)
            val shape = Path().apply { addRoundRect(area, radius, radius, Path.Direction.CW) }
            fill.shader = LinearGradient(0f, 0f, w * .35f, h, 0xff343a44.toInt(), 0xff1f1f22.toInt(), Shader.TileMode.CLAMP)
            c.drawPath(shape, fill)
            fill.shader = null
            c.save()
            c.clipPath(shape)
            if (look.style != "pulse") {
                val warm = look.kind == "alerts" && count > 0
                fill.color = fade(if (warm) 0xffc857 else Color.WHITE, if (warm) 18 else 12)
                fun hill(a: Float, b: Float, d: Float) = Path().apply {
                    moveTo(0f, h * a); cubicTo(w * .2f, h * (a - .26f), w * .36f, h * (a - .13f), w * .53f, h * b)
                    cubicTo(w * .7f, h * (b + .2f), w * .86f, h * (b + .12f), w, h * d); lineTo(w, h); lineTo(0f, h); close()
                }
                c.drawPath(hill(.54f, .58f, .4f), fill)
                c.drawPath(hill(.8f, .74f, .64f), fill)
            }
            content()
            c.restore()
            line.shader = null
            line.color = 0x38ffffff
            line.strokeWidth = 1f
            c.drawRoundRect(RectF(.5f, .5f, w - .5f, h - .5f), radius - .5f, radius - .5f, line)
        }

        fun draw() = ground()

        private fun content() {
            if (row == null) {
                val y = h / 2
                if (tall) bubble("server", w / 2, y - 24, 40f, machineTone())
                text(prompt, w / 2, if (tall) y + 20 else y, 14f, room = w - 28, align = 1)
                return
            }
            when (look.kind) {
                "metric" -> metric()
                "alerts" -> alerts()
                else -> overview()
            }
        }

        /** What stands in the way of trusting the numbers, or null. */
        private fun trouble() = when {
            offline -> words("No contact")
            old -> words("Old reading")
            else -> null
        }

        /** The small round mark at the end of a short header. Returns the room it takes. */
        private fun badge(middle: Float, end: Float = w - 14): Float {
            if (count < 0 && !muted) return 0f
            if (count <= 0) {
                fill.color = if (muted) 0x26ffffff else fade(0x9fe3bf, 38)
                c.drawCircle(at(end - 12), middle, 12f, fill)
                icon(if (muted) "warning" else "check", at(end - 12), middle, 14f, if (muted) DIM else GREEN, 2.5f)
                return 30f
            }
            fill.color = fade(0xffc857, 48)
            c.drawRoundRect(box(end - 44, middle - 12, 44f, 24f), 12f, 12f, fill)
            icon("warning", at(end - 31), middle, 14f, AMBER)
            text(if (count > 99) "99" else "$count", end - 14, middle, 12.5f, AMBER, align = 1)
            return 50f
        }

        private fun pill(y: Float) {
            val bad = count > 0 || muted
            if (count < 0 && !muted) return
            val value = listOfNotNull(trouble(), when {
                count > 0 -> "$count · " + row!!.optString("alert")
                count == 0 && !muted -> words("No alerts")
                else -> null
            }).joinToString(" · ")
            val ink = if (count > 0) AMBER else if (muted) DIM else GREEN
            val pen = TextPaint().apply { typeface = medium; textSize = 12.5f }
            val width = min(pen.measureText(value) + 46, w - 32)
            fill.color = when {
                look.style == "pulse" -> if (bad) 0xe633291a.toInt() else 0xe61d2a25.toInt()
                count > 0 -> fade(0xffc857, 48)
                muted -> 0x24ffffff
                else -> fade(0x9fe3bf, 38)
            }
            c.drawRoundRect(box(16f, y, width, 28f), 14f, 14f, fill)
            icon(if (bad) "warning" else "check", at(16 + 20f), y + 14, 15f, ink, 2.2f)
            text(value, 16 + 33f, y + 14, 12.5f, ink, medium, width - 44)
        }

        /** The full header of a large card. */
        private fun header(title: String = name, end: Float = 0f) {
            bubble("server", 33f, 31f, 34f, machineTone())
            var room = w - 16
            icon("refresh", at(w - 25), 31f, 17f, if (busy) fade(WHITE, 90) else 0xffe8e6e3.toInt(), 2f)
            room -= 26
            room -= text(if (busy) words("Refreshing…") else clock, room, 31f, 12f, DIM, medium, w * .32f, 2) + 10 + end
            text(title, 60f, 31f, 16f, room = room - 60)
        }

        private fun overview() {
            val shown = labels.keys.mapNotNull { key -> value(key)?.let { key to it } }
            if (look.style == "pulse") return pulse(shown)
            if (wide && tall) {
                header()
                val bottom = if (h >= 176) h - 50 else h - 10
                if (h >= 176) pill(h - 42)
                grid(shown, 14f, 54f, w - 28, bottom - 54, max(1, shown.size), true)
            } else if (wide) {
                if (look.style == "tube" && h >= 84) {
                    val taken = badge(23f)
                    val time = if (count > 0 && !muted) 0f else text(trouble() ?: clock, w - 14 - taken, 23f, 12f, DIM, medium, 90f, 2)
                    text(name, 16f, 23f, 14f, room = w - 46 - taken - time)
                    grid(shown, 16f, 38f, w - 28, h - 48, max(1, shown.size), false)
                } else {
                    val roomy = h >= 84
                    bubble("server", 31f, if (roomy) h / 2 - 22 else h / 2 - 12, if (roomy) 30f else 24f, machineTone())
                    if (count > 0 || muted) {
                        fill.color = if (count > 0) 0xffffc857.toInt() else grey.light
                        val y = if (roomy) h / 2 - 33 else h / 2 - 21
                        c.drawCircle(at(44f), y, 9f, fill)
                        text(if (count > 0) "${min(count, 99)}" else "!", 44f, y, 10.5f, INK, bold, align = 1)
                    }
                    text(name, 16f, if (roomy) h / 2 + 8 else h / 2 + 10, 13.5f, room = 84f)
                    text(trouble() ?: clock, 16f, if (roomy) h / 2 + 25 else h / 2 + 25, 11f, DIM, medium, 84f)
                    grid(shown, 108f, 8f, w - 118, h - 16, max(1, shown.size), false)
                }
            } else {
                val line = if (h >= 84) (if (tall) 26f else 20f) else 0f
                if (line > 0) text(name, 14f, line, if (tall) 16f else 13.5f, room = w - 34 - badge(line))
                val top = if (line > 0) line * 2 - 4 else 6f
                val few = if (tall) shown else shown.take(2)
                val foot = tall && h >= 200
                grid(few, 12f, top, w - 24, h - top - if (foot) 26 else 8, 2, false)
                if (foot) text(trouble() ?: clock, w / 2, h - 15, 11.5f, DIM, medium, w - 28, 1)
            }
        }

        private fun grid(shown: List<Pair<String, Int>>, x: Float, y: Float, width: Float, height: Float, columns: Int, label: Boolean) {
            val rows = max(1, (shown.size + columns - 1) / columns)
            shown.forEachIndexed { i, (key, value) ->
                val cell = width / columns
                // A row that is not full, on a machine without a temperature, stands in the middle.
                val gap = (columns - min(columns, shown.size - i / columns * columns)) * cell / 2
                cell(key, value, x + gap + i % columns * cell, y + i / columns * (height / rows), cell, height / rows, label)
            }
        }

        private fun cell(key: String, value: Int, x: Float, y: Float, width: Float, height: Float, label: Boolean) {
            if (look.style == "tube") return tubeCell(key, value, x, y, width, height, label)
            val under = if (label && height >= 70) 20f else 0f
            val size = min(min(width - 6, height - under - 4), 128f)
            val middle = y + (height - under) / 2
            if (look.style == "orb") orb(key, value, x + width / 2, middle, size) else ring(key, value, x + width / 2, middle, size)
            if (under > 0) text(words(labels.getValue(key)), x + width / 2, middle + size / 2 + 12, 12f, 0xffe2e0dd.toInt(), medium, width - 4, 1)
        }

        private fun ring(key: String, value: Int, cx: Float, cy: Float, size: Float) {
            val tone = tone(key, value)
            val thick = size * .105f
            val r = size / 2 - thick / 2
            val area = RectF(at(cx) - r, cy - r, at(cx) + r, cy + r)
            line.strokeWidth = thick
            line.shader = null
            line.color = 0x1fffffff
            c.drawArc(area, 130f, 280f, false, line)
            line.color = Color.WHITE
            line.shader = gradient(area, tone)
            val turn = 280f * value.coerceIn(0, 100) / 100
            if (rtl) c.drawArc(area, 50f, -turn, false, line) else c.drawArc(area, 130f, turn, false, line)
            line.shader = null
            number(key, value, cx, cy, size * .275f, 1)
            icon(key, at(cx), cy + size * .4f, size * .2f, tone.light, 2.2f)
        }

        /** Water at a level, with a second, paler wave behind the first. */
        private fun water(area: RectF, value: Int, radius: Float, tone: Tone, by: Float) {
            val shape = Path().apply { addRoundRect(area, radius, radius, Path.Direction.CW) }
            fill.color = 0x1affffff
            c.drawPath(shape, fill)
            c.save()
            c.clipPath(shape)
            val rise = min(5f, area.width() * .07f + 1)
            val level = area.bottom - area.height() * value.coerceIn(0, 100) / 100
            fun wave(y: Float, a: Float) = Path().apply {
                val s = area.width()
                moveTo(area.left, y)
                cubicTo(area.left + s * .25f, y - a, area.left + s * .3f, y - a, area.left + s * .5f, y)
                cubicTo(area.left + s * .7f, y + a, area.left + s * .8f, y + a, area.right, y)
                lineTo(area.right, area.bottom); lineTo(area.left, area.bottom); close()
            }
            if (value > 0) {
                fill.color = fade(shade(tone.light, by), 115)
                c.drawPath(wave(level - 3, -rise), fill)
                fill.color = Color.WHITE
                fill.shader = LinearGradient(0f, area.bottom, 0f, area.top, shade(tone.deep, by), shade(tone.light, by), Shader.TileMode.CLAMP)
                c.drawPath(wave(level, rise), fill)
                fill.shader = null
            }
            c.restore()
            line.shader = null
            line.color = 0x4dffffff
            line.strokeWidth = 1.2f
            c.drawPath(shape, line)
        }

        private fun orb(key: String, value: Int, cx: Float, cy: Float, size: Float) {
            val area = RectF(at(cx) - size / 2, cy - size / 2, at(cx) + size / 2, cy + size / 2)
            water(area, value, size / 2, tone(key, value), .8f)
            fill.color = 0x3dffffff
            c.save()
            c.rotate(-24f, area.left + size * .37f, area.top + size * .165f)
            c.drawOval(area.left + size * .2f, area.top + size * .09f, area.left + size * .54f, area.top + size * .24f, fill)
            c.restore()
            number(key, value, cx, cy - size * .06f, size * .275f, 1, true)
            icon(key, at(cx), cy + size * .28f, size * .21f, Color.WHITE)
        }

        private fun tubeCell(key: String, value: Int, x: Float, y: Float, width: Float, height: Float, label: Boolean) {
            val tone = tone(key, value)
            val tall = min(height - 8, 150f)
            val thick = min(tall * .3f, width * if (label) .22f else .3f).coerceIn(12f, 44f)
            val middle = y + height / 2
            water(box(x + 3, middle - tall / 2, thick, tall), value, thick / 2, tone, 1f)
            val left = x + 3 + thick + 7
            val room = x + width - left
            val size = min(min(room * .4f, tall * .34f), 40f)
            val names = label && tall >= 64
            val centre = if (names) middle - 1 else middle + size * .38f
            icon(key, at(left + size * .4f), centre - size * .95f, size * .8f, tone.light)
            number(key, value, left, centre, size)
            if (names) text(words(labels.getValue(key)), left, centre + size * .9f, 11f, 0xffdcd9d5.toInt(), medium, room - 2)
        }

        private fun stat(key: String, value: Int, x: Float, middle: Float, size: Float) {
            bubble(key, x + size / 2, middle, size, tone(key, value))
            number(key, value, x + size + 7, middle, size * .62f)
        }

        private fun history(key: String): List<Float?> {
            val list = row?.optJSONObject("history")?.optJSONArray(key) ?: return emptyList()
            return (0 until list.length()).map { if (list.isNull(it)) null else list.getDouble(it).toFloat() }
        }

        /** A smooth line of the last hour. Time always runs from left to right, and a gap stays a gap. */
        private fun chart(key: String, area: RectF, tone: Tone) {
            val points = history(key)
            if (points.count { it != null } < 2) return
            val step = area.width() / (points.size - 1)
            fun y(value: Float) = area.bottom - 5 - value.coerceIn(0f, 100f) / 100 * (area.height() - 10)
            var i = 0
            while (i < points.size) {
                if (points[i] == null) { i++; continue }
                var end = i
                while (end + 1 < points.size && points[end + 1] != null) end++
                if (end > i) {
                    val path = Path()
                    path.moveTo(area.left + i * step, y(points[i]!!))
                    for (n in i + 1..end) {
                        val half = area.left + (n - .5f) * step
                        path.cubicTo(half, y(points[n - 1]!!), half, y(points[n]!!), area.left + n * step, y(points[n]!!))
                    }
                    val under = Path(path).apply {
                        lineTo(area.left + end * step, area.bottom); lineTo(area.left + i * step, area.bottom); close()
                    }
                    fill.color = Color.WHITE
                    fill.shader = LinearGradient(0f, area.top, 0f, area.bottom, fade(tone.deep, 160), fade(tone.deep, 12), Shader.TileMode.CLAMP)
                    c.drawPath(under, fill)
                    fill.shader = null
                    line.shader = null
                    line.color = tone.light
                    line.strokeWidth = 2.4f
                    c.drawPath(path, line)
                }
                i = end + 1
            }
        }

        private fun chartBox(key: String, area: RectF, tone: Tone) {
            val shape = Path().apply { addRoundRect(area, 14f, 14f, Path.Direction.CW) }
            fill.color = 0x0fffffff
            c.drawPath(shape, fill)
            c.save()
            c.clipPath(shape)
            chart(key, area, tone)
            c.restore()
        }

        private fun pulse(shown: List<Pair<String, Int>>) {
            val main = shown.firstOrNull() ?: return
            val tone = tone(main.first, main.second)
            val rest = shown.drop(1)
            if (wide && tall) {
                chart(main.first, RectF(0f, h - min(h * .34f, 110f), w, h), tone)
                header()
                val size = min(50f, h * .24f)
                number(main.first, main.second, 18f, 56 + size * .56f, size)
                text(words(labels.getValue(main.first)) + " · " + words("Last hour"), 18f, 56 + size * 1.32f, 12f, 0xffe9e6e2.toInt(), medium, w * .5f)
                val space = min(33f, (h - 106) / max(1, rest.size))
                rest.forEachIndexed { i, (key, value) -> stat(key, value, w - 90, 60 + space * (i + .5f), min(26f, space - 3)) }
                if (h >= 176) pill(h - 41)
            } else if (wide) {
                val roomy = h >= 84
                val middle = if (roomy) h - 38 else h / 2
                if (roomy) {
                    val taken = badge(23f)
                    val time = if (count > 0 && !muted) 0f else text(trouble() ?: clock, w - 14 - taken, 23f, 12f, DIM, medium, 90f, 2)
                    text(name, 16f, 23f, 14f, room = w - 46 - taken - time)
                }
                number(main.first, main.second, 16f, middle, 32f)
                val stats = listOf("ram", "temperature", "disk").mapNotNull { key -> rest.find { it.first == key } }.take(2)
                val from = w - 80 * stats.size
                if (from - 110 > 40) chartBox(main.first, box(98f, middle - 22, from - 110, 44f), tone)
                stats.forEachIndexed { i, (key, value) -> stat(key, value, from + 80 * i, middle, 25f) }
            } else {
                val line = if (tall) 26f else 20f
                if (tall) {
                    val foot = 48f
                    chart(main.first, RectF(0f, h - foot - min(h * .32f, 90f), w, h - foot), tone)
                    number(main.first, main.second, 14f, 66f, 42f)
                    text(words(labels.getValue(main.first)), 14f, 100f, 12f, 0xffe9e6e2.toInt(), medium, w - 28)
                    val stats = listOf("ram", "temperature", "disk").mapNotNull { key -> rest.find { it.first == key } }.take(2)
                    stats.forEachIndexed { i, (key, value) -> stat(key, value, 14 + i * (w - 24) / 2, h - 26, 24f) }
                } else {
                    chart(main.first, RectF(0f, h * .5f, w, h), tone)
                    number(main.first, main.second, 14f, if (h >= 84) h * .56f else h / 2, 32f)
                }
                if (h >= 84) text(name, 14f, line, if (tall) 16f else 13.5f, room = w - 34 - badge(line))
            }
        }

        private fun metric() {
            val key = look.metric
            val title = words(labels.getValue(key))
            val value = value(key)
            if (value == null) {
                text(title, w / 2, h / 2 - 10, 15f, room = w - 28, align = 1)
                text(trouble() ?: "–", w / 2, h / 2 + 12, 13f, DIM, medium, w - 28, 1)
                return
            }
            val tone = tone(key, value)
            val under = name + (trouble() ?: clock).let { if (it.isEmpty()) "" else " · $it" }
            if (look.style == "pulse") {
                chart(key, RectF(0f, h * if (tall) .56f else .46f, w, h), tone)
                if (wide && tall) header(title) else if (h >= 84) text(title, 14f, if (tall) 26f else 20f, if (tall) 16f else 13.5f,
                    room = w - 34 - badge(if (tall) 26f else 20f))
                val size = if (tall) 50f else 34f
                val middle = if (tall) (if (wide) 82f else 72f) else if (h >= 84) h * .55f else h / 2
                val length = number(key, value, if (wide) 18f else 14f, middle, size)
                if (tall) text(under, if (wide) 18f else 14f, middle + 38, 12f, 0xffe9e6e2.toInt(), medium, w - 32)
                else if (wide) text(under, 32 + length, middle + 6, 12f, 0xffe9e6e2.toInt(), medium, w - length - 48)
                return
            }
            fun figure(x: Float, y: Float, width: Float, height: Float) {
                if (look.style == "tube") {
                    val room = min(width, height * 1.15f)
                    tubeCell(key, value, x + (width - room) / 2, y, room, height, false)
                } else cell(key, value, x, y, width, height, false)
            }
            if (wide && tall) {
                header(title)
                val half = min(h - 64, w * .46f)
                figure(12f, 54f, half, h - 64)
                val left = 24 + half
                chartBox(key, box(left, 62f, w - left - 16, h - 110), tone)
                text(words("Last hour"), left, h - 33, 12f, DIM, medium, w - left - 16)
                text(name, left, h - 18, 12f, 0xffe9e6e2.toInt(), medium, w - left - 16)
            } else if (wide) {
                val side = if (look.style == "tube") h * 1.05f else h - 16
                figure(12f, 8f, side, h - 16)
                val left = side + 24
                val room = min(104f, w - left - 12)
                text(title, left, h / 2 - 18, 15f, room = room)
                text(name, left, h / 2 + 2, 12f, DIM, medium, room)
                text(trouble() ?: clock, left, h / 2 + 19, 12f, DIM, medium, room)
                val from = left + room + 10
                if (w - from - 16 > 50) chartBox(key, box(from, h / 2 - min(32f, h / 2 - 10), w - from - 16, min(64f, h - 20)), tone)
            } else if (tall) {
                text(title, 14f, 26f, 16f, room = w - 34 - badge(26f))
                figure(12f, 46f, w - 24, h - 78)
                text(under, w / 2, h - 17, 11.5f, DIM, medium, w - 24, 1)
            } else {
                val side = if (look.style == "tube") min(h * 1.05f, w * .56f) else min(h - 16, w * .46f)
                figure(10f, 8f, side, h - 16)
                val left = side + 18
                text(title, left, h / 2 - 9, 14f, room = w - left - 10, least = .7f)
                text(trouble() ?: name, left, h / 2 + 10, 11f, DIM, medium, w - left - 10)
            }
        }

        private fun alerts() {
            val list = row!!.optJSONArray("alerts")
            val rows = (0 until (list?.length() ?: 0)).map { list!!.getJSONObject(it) }
            val top = rows.firstOrNull()?.optString("title") ?: row.optString("alert")
            fun level(item: JSONObject) = when {
                muted -> grey
                item.optString("level") == "error" -> red
                item.optString("level") == "warning" -> amber
                else -> tones.getValue("ram")
            }
            if (count <= 0) {
                if (wide && tall) header()
                val say = trouble() ?: words("No alerts")
                val tone = if (muted || count < 0) grey else Tone(GREEN, 0xff5fc794.toInt())
                val mark = if (muted || count < 0) "warning" else "check"
                if (tall) {
                    val y = if (wide) h / 2 + 8 else h / 2 - 10
                    bubble(mark, w / 2, y, 48f, tone)
                    text(say, w / 2, y + 42, 14f, room = w - 24, align = 1)
                    if (!wide) text(name, 14f, 26f, 16f, room = w - 28)
                } else {
                    bubble(mark, 34f, h / 2, 36f, tone)
                    text(name, 62f, h / 2 - 9, 14f, room = w - 74)
                    text(say, 62f, h / 2 + 11, 12f, DIM, medium, w - 74)
                }
                return
            }
            if (look.style == "count" || !tall) {
                val number = if (count > 99) "99" else "$count"
                val more = if (count > 1) "+${count - 1}" else null
                val first = rows.firstOrNull()?.optLong("time")?.takeIf { it > 0 }?.let { stamp(it) }
                val foot = listOfNotNull(trouble(), first, more).joinToString(" · ")
                val ink = if (muted) DIM else AMBER
                if (tall) {
                    if (wide) header() else text(name, 14f, 26f, 16f, room = w - 28)
                    val y = if (wide) h * .5f else h * .39f
                    val length = text(number, 16f, y, 66f, ink, bold)
                    text(words("Alerts"), 26 + length, y + 14, 13f, ink, medium, w - length - 36)
                    text(top, 16f, h * .74f, 14f, font = semi, room = w - 28)
                    text(foot, 16f, h * .74f + 20, 12f, DIM, medium, w - 28)
                } else {
                    val length = text(number, 16f, h / 2, min(46f, h * .5f), ink, bold)
                    val left = 30 + length
                    text(name, left, h / 2 - 20, 13.5f, room = w - left - 14)
                    text(top, left, h / 2 + 1, 13f, font = medium, room = w - left - 14)
                    text(foot, left, h / 2 + 20, 11.5f, DIM, medium, w - left - 14)
                }
                return
            }
            if (wide) header() else text(name, 14f, 26f, 16f, room = w - 34 - badge(26f))
            val from = if (wide) 58f else 48f
            val fit = ((h - from - 6) / 50).toInt().coerceIn(1, 3)
            val step = min(54f, (h - from - 8) / fit)
            rows.take(fit).forEachIndexed { i, item ->
                val y = from + i * step
                val edge = if (wide) 16f else 10f
                fill.color = 0x12ffffff
                c.drawRoundRect(box(edge, y, w - edge * 2, step - 8), (step - 8) / 2, (step - 8) / 2, fill)
                val kind = item.optString("kind")
                val tone = level(item)
                bubble(if (tones.containsKey(kind)) kind else "warning", edge + step / 2 - 3, y + step / 2 - 4, step - 20, tone)
                val time = item.optLong("time").takeIf { wide && it > 0 }?.let {
                    text(stamp(it), w - edge - 14, y + step / 2 - 4, 12f, DIM, medium, 90f, 2) + 8
                } ?: 0f
                title(item.optString("title"), edge + step - 4, y + step / 2 - 4, w - edge * 2 - step - 8 - time)
            }
        }
    }
}
