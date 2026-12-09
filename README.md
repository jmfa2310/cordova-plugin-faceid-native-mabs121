# cordova-plugin-faceid-native

## v1.1.9 - MABS 12.1 lightweight package

- Stores a single shared `facenet.tflite` model in `src/shared/` instead of duplicating the same ~23.7 MB binary for Android and iOS.
- Android and iOS both package that same model through `plugin.xml`.
- Keeps v1.1.8 continuous capture, coloured 2-second feedback, camera switching, recognition-distance tuning, PT2 templates and local 1:N matching unchanged.
- Intended for a clean, single-commit GitHub repository to reduce plugin fetch size and avoid MABS fetch timeouts.


## v1.1.8 - Clearer continuous-capture feedback

- Recognition success now shows a green feedback banner.
- Recognition failure now shows a red feedback banner.
- Feedback remains visible for 2 seconds before the next capture is enabled.
- The capture button and status area were moved upward on Android and iOS for easier use above system navigation controls.
- Keeps the increased recognition distance introduced in v1.1.7.
- Diagnostic JavaScript alerts are not required and should be removed from the OutSystems integration.


## v1.1.7 - Increased recognition distance

- Reduced the minimum accepted face width to 12% of the frame on Android and iOS.
- Android live preview now enables capture at the same 12% threshold.
- Android final ML Kit detection remains permissive at 10%, while the 12% acceptance rule is applied afterwards.
- Keeps continuous manual capture, front/rear camera switching, protected templates and local 1:N matching unchanged.

## v1.1.6 - Manual continuous recognition

- Android and iOS: removed the automatic 3-2-1 capture flow.
- The native camera now shows a **Capturar** button.
- Added `captureAndMatchContinuous` for a recognition session that stays open between people.
- Each press captures one photo, waits for the recognition result, shows feedback, and immediately rearms the camera for the next person.
- The user can close the continuous session with **Cancelar**.
- `captureTemplate` remains a one-person enrollment flow but now also uses manual capture.
- Front/rear camera selection is preserved and the last camera choice remains stored on the device.
- Android validates the face in the live preview before enabling capture. If the face is too far away it shows **Aproxime-se da câmara** instead of producing a technical error.
- Android and iOS now choose the main, central face instead of rejecting the image simply because another smaller/off-centre face was detected. This reduces false multiple-face errors caused by reflections in glass/mirrors behind the person.
- FaceNet processing, PT2 protected templates, threshold and min-gap matching remain unchanged.
- Active liveness (blink/head turn) remains disabled in this branch.

> Note: manual capture is not active liveness/PAD. Reflections are filtered heuristically by selecting the primary centred face; this is not a presentation-attack defence.

### Continuous OutSystems integration

The plugin exposes:

```javascript
window.FaceIDNative.captureAndMatchContinuous(threshold, minGap, onResult, onError);
```

The native callback stays alive during the camera session. Each capture produces one result. Closing the camera emits a final result with `sessionEnded = true`. In an OutSystems JavaScript element, call a Client Action from `onResult` using `$actions.<ActionName>(...)` so each successful recognition can register the point without closing the camera.
