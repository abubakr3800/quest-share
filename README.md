# Quest Files

## Build
1. `flutter create --org com.quest --platforms android quest_files`
2. Copy the files from this zip over the new project (replace existing ones). Delete `test/widget_test.dart`.
3. `cd quest_files && flutter pub get && flutter build apk --release`

## Install (developer mode on, USB cable)
    adb install -r build/app/outputs/flutter-apk/app-release.apk
    adb shell appops set --uid com.quest.quest_files MANAGE_EXTERNAL_STORAGE allow

The app appears under "Unknown Sources" in the headset library.

## Use
Press Start, open the shown https address on a device on the same network, accept the
certificate warning (self-signed certificate), and enter the PIN.

## Limits
- Android/data and Android/obb are blocked by Android.
- Keep the app open and the headset awake during transfers.
- Commit this to git and push it, so the source is not lost again.
