# ONNX Runtime: JNI looks up these Java classes by name (for example
# `ai.onnxruntime.TensorInfo`) while converting model outputs. R8 cannot see
# those native references, so without a keep rule it strips/renames the classes
# and the first inference aborts with:
#   java.lang.ClassNotFoundException: ai.onnxruntime.TensorInfo
#   Fatal signal 6 (SIGABRT)
# Keep the whole runtime surface used by flutter_onnxruntime.
-keep class ai.onnxruntime.** { *; }
-keep class com.microsoft.onnxruntime.** { *; }
-keepclasseswithmembernames class ai.onnxruntime.** { native <methods>; }
-dontwarn ai.onnxruntime.**
-dontwarn com.microsoft.onnxruntime.**
