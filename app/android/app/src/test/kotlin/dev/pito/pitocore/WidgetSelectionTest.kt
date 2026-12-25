package dev.pito.pitocore

// A plain JVM test. This model has no Android or test-library dependencies.
fun main() {
    val legacy = WidgetSelection.read(null, oldMachine = "previous", onlyMachine = "different")
    check(legacy == WidgetSelection("previous", "overview", "cpu", "ring"))
    val edited = WidgetSelection.read(mapOf("machine" to "chosen", "kind" to "alerts", "style" to "count"),
        oldMachine = "previous")
    check(edited == WidgetSelection("chosen", "alerts", "cpu", "count"))
    check(WidgetSelection.read(edited.fields()) == edited)
    check(WidgetSelection.read(mapOf("kind" to "alerts", "style" to "orb")).style == "list")
    check(WidgetSelection.read(mapOf("kind" to "strange", "style" to "strange")).style == "ring")
    check(WidgetSelection.read(null, onlyMachine = "sole").machine == "sole")
    println("Widget selection migration and defaults passed")
}
