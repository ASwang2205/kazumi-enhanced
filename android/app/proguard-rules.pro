# SWIG binds libtorrent native methods and callbacks by class/member name.
-keep class org.libtorrent4j.swig.** { *; }
-keep class * extends org.libtorrent4j.swig.alert_listener { *; }
