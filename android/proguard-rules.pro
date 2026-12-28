# Green Wallet — aturan R8/ProGuard untuk ML Kit Text Recognition.
# Upload file ini ke: android/app/proguard-rules.pro
#
# Penyebab error build:
#   Missing class com.google.mlkit.vision.text.korean.KoreanTextRecognizerOptions
#   Execution failed for task ':app:minifyReleaseWithR8'
#
# Plugin google_mlkit_text_recognition mereferensikan opsi semua aksara
# (Chinese, Devanagari, Japanese, Korean), padahal Green Wallet hanya
# memakai aksara Latin untuk scan struk, jadi kelas aksara lain memang
# tidak ikut dibundel. R8 menganggapnya error; aturan -dontwarn di
# bawah memberi tahu R8 bahwa kelas-kelas itu memang sengaja tidak ada
# dan tidak akan dipanggil saat aplikasi berjalan.

-dontwarn com.google.mlkit.vision.text.chinese.**
-dontwarn com.google.mlkit.vision.text.devanagari.**
-dontwarn com.google.mlkit.vision.text.japanese.**
-dontwarn com.google.mlkit.vision.text.korean.**
