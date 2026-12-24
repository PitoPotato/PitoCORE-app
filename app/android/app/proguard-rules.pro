# ML Kit creates these by name. Its own rule keeps the classes but not their constructors, so without this
# the QR scanner never starts in a release build.
-keep class * implements com.google.firebase.components.ComponentRegistrar { void <init>(); }
