package dev.pito.pitocore

/** The saved choice is independent of the provider size and of Android's widget id. */
internal data class WidgetSelection(val machine: String?, val kind: String, val metric: String, val style: String) {
    fun fields() = mapOf("machine" to machine, "kind" to kind, "metric" to metric, "style" to style)

    companion object {
        val metrics = listOf("cpu", "ram", "disk", "temperature")

        fun read(fields: Map<String, *>?, oldMachine: String? = null, onlyMachine: String? = null): WidgetSelection {
            val kind = when (val value = fields?.get("kind")) {
                "metric", "alerts" -> value as String
                else -> "overview"
            }
            val metric = (fields?.get("metric") as? String)?.takeIf { it in metrics } ?: "cpu"
            val styles = if (kind == "alerts") listOf("list", "count") else listOf("ring", "pulse", "tube", "orb")
            val style = (fields?.get("style") as? String)?.takeIf { it in styles } ?: styles.first()
            val machine = (fields?.get("machine") as? String)?.takeIf { it.isNotBlank() }
            return WidgetSelection(machine ?: oldMachine ?: onlyMachine, kind, metric, style)
        }
    }
}
