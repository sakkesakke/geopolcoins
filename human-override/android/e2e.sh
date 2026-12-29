#!/bin/bash
# Human Override (c) 2026 Amghar Said - end-to-end test on an Android emulator (run by the CI workflow).
set -u
PKG=app.mindveto                                      # Play applicationId
ACT=xyz.geopolcoins.humanoverride.MainActivity        # Java package (namespace) is unchanged
adb install -r "$1" || exit 1
adb shell appops set $PKG ACTIVATE_VPN allow          # same as the user tapping "OK" on the VPN dialog
adb shell am start -n $PKG/$ACT; sleep 6
tap() {   # tap the first element whose text contains $1
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null; adb pull /sdcard/ui.xml /tmp/ui.xml >/dev/null
  python3 - "$1" <<'PY'
import re, sys, subprocess
x = open('/tmp/ui.xml', encoding='utf-8').read()
for m in re.finditer(r'<node [^>]*text="([^"]*)"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', x):
    if sys.argv[1].lower() in m.group(1).lower():
        a, b, c, d = map(int, m.groups()[1:]); subprocess.run(['adb', 'shell', 'input', 'tap', str((a + c) // 2), str((b + d) // 2)]); print('tapped', m.group(1)); break
else: print('not found', sys.argv[1]); sys.exit(1)
PY
}
look() { adb shell "ping -c 1 -W 3 $1 2>&1" | head -1; }
echo "== before"; for h in chatgpt.com www.google.com; do echo "$h: $(look $h)"; done
tap "I agree" || exit 1; sleep 2
tap "AI ALLOWED" || exit 1; sleep 2
tap "Continue" || { echo "FAIL: VPN disclosure not shown"; exit 1; }; sleep 6
adb shell uiautomator dump /sdcard/ui.xml >/dev/null; adb pull /sdcard/ui.xml /tmp/ui.xml >/dev/null
grep -qi "AI BLOCKED" /tmp/ui.xml && echo "UI: AI BLOCKED shown" || { echo "FAIL: button did not switch"; exit 1; }
echo "== while blocking"; fail=0
for h in chatgpt.com claude.ai gemini.google.com chat.openai.com chat.com duck.ai chatgpt-com.translate.goog lmarena.ai; do r=$(look $h); echo "$h: $r"; echo "$r" | grep -qi "unknown host" || { echo "FAIL: $h not blocked"; fail=1; }; done
for h in www.google.com example.org wikipedia.org; do r=$(look $h); echo "$h: $r"; echo "$r" | grep -qi "unknown host" && { echo "FAIL: $h wrongly blocked"; fail=1; }; done
adb shell "dumpsys connectivity | grep -i 'VPN' | head -3"
echo "== PIN lock: a wrong PIN must say so next to the PIN box, the right PIN must work"
ui() { adb shell uiautomator dump /sdcard/ui.xml >/dev/null; adb pull /sdcard/ui.xml /tmp/ui.xml >/dev/null; }
type_pin() { tap "4 to 12 digits" || return 1; sleep 1; adb shell input text "$1"; sleep 1; adb shell input keyevent 111; sleep 1; }
adb shell am start -n $PKG/$ACT; sleep 2
type_pin 4821 && tap "Set PIN" || { echo "FAIL: could not set a PIN"; fail=1; }; sleep 3
type_pin 1111 && tap "AI BLOCKED" || { echo "FAIL: could not try a wrong PIN"; fail=1; }; sleep 6; ui
grep -q 'text="Wrong PIN. Try again."' /tmp/ui.xml && echo "wrong PIN: message shown" || { echo "FAIL: no message after a wrong PIN"; fail=1; }
grep -q 'text="AI BLOCKED' /tmp/ui.xml && echo "wrong PIN: still blocking" || { echo "FAIL: a wrong PIN changed the block"; fail=1; }
type_pin 4821 && tap "AI BLOCKED"; sleep 5; ui
grep -q 'text="AI ALLOWED' /tmp/ui.xml && echo "right PIN: switched off" || { echo "FAIL: the right PIN did not switch off"; fail=1; }
grep -q 'text="Wrong PIN. Try again."' /tmp/ui.xml && { echo "FAIL: old message still shown"; fail=1; }
tap "AI ALLOWED"; sleep 5
echo "== camera guard (informative: needs an emulated camera)"
adb shell am start -n $PKG/$ACT; sleep 2
found=0; for i in 1 2 3 4 5 6 7 8; do if tap "Warn me when" >/dev/null 2>&1; then found=1; break; fi; adb shell input swipe 500 1400 500 900 400; sleep 1; done
if [ $found = 1 ]; then echo "guard switch tapped"; sleep 2
  adb shell am start -a android.media.action.STILL_IMAGE_CAMERA >/dev/null 2>&1; sleep 8
  adb shell dumpsys notification --noredact 2>/dev/null | grep -qi "camera is being used" && echo "guard: camera notification shown" || echo "WARN: no camera notification (emulator may have no camera)"
  adb shell input keyevent KEYCODE_HOME
else echo "WARN: guard switch not found"; fi
exit $fail
