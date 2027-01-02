# Troubleshooting

One page, no internet needed.

**A red REC tile that turned grey is not a lost recording.** The phone keeps recording without Studio. Check the phone before you touch anything.

| Problem | Do this |
| --- | --- |
| Camera is offline | Is DenCam open on the phone? Same Wi-Fi as the laptop? Switch the phone's Wi-Fi off and on. It returns within 15 seconds |
| Camera is "not armed" | Press **Record all**, it turns the camera on. Does it stay that way with a picture: update DenCam on the phone. Up to 1.3.0 it could get stuck there until the app was opened again |
| No camera connects | The router isolates devices (AP or client isolation, guest network): turn that off. Windows: set the network to Private. Mac: System Settings > Privacy & Security > Local Network > DenCam Studio on. VPN off on both |
| Phone leaves the Wi-Fi because it has no internet | Android: tap "stay connected" or turn mobile data off. iPhone: turn off Wi-Fi Assist under Mobile Data |
| Scanning does not work | Setup > Enter by hand. Address and code are in Studio's Add camera window. Compare the ID, then pair |
| "Refused" on the phone | It was removed in Studio, or Studio has a new identity. Pair again. Recordings are safe |
| Not ready: storage | Copy, check and delete old sessions, or choose a lower format or planned length |
| Not ready: no images | Turn the camera off and arm it again. Close other camera apps. Restart the phone |
| Camera problem while recording | Finished files are safe. On the phone tap Dismiss, wait for Ready, start this camera from its settings in Studio |
| iPhone says Interrupted | A call, the lock button or another app took the camera. Everything up to that moment is saved. Open DenCam, dismiss, start it again. Turn on a Focus |
| Phone is hot | Take the case off, more air, out of the sun or light. Use 1080p30. Charge with a slower charger |
| Picture is old, REC still counts | Only the preview is slow. The recording is fine |
| Preview is choppy | Click the camera. **Preview** at the bottom of its settings shows the pictures per second and their age, and a yellow line says why a phone sends less. Use a 5 GHz network, keep the router close, and set **Preview pictures** to Smoothest |
| Bands or flicker in the picture | Set **Exposure** to Manual and the shutter to 1/50 or 1/100 where mains is 50 Hz, 1/60 or 1/120 where it is 60 Hz. Some LED lights need other values |
| 0.5× is grey while recording | That needs another lens, and changing it would end the file. On an iPhone choose the lens **Back, all lenses** before the take |
| Stop is not confirmed | Stop on the phone: hold the dimmed screen for two seconds. Studio closes the session when the phone returns |
| Drive not connected / different drive | Connect the original drive. Copying continues by itself. For another drive choose its folder; finished files are not moved |
| Copying is slow | Put laptop and phones near the router, use 5 GHz, copy one phone at a time in Settings, or finish at home |
| Copying fails again and again | Export on the phone: Android Export to Downloads (USB), iPhone Save to Files (USB-C drive or AirDrop). In Studio: Sessions > Import from a phone folder. Every file is checked |
| A file is listed as `.corrupt` | The phone died while writing it. It cannot be played. All files before it are complete |
| iPhone: DenCam does not open any more | The certificate expired or was revoked. Sign and install again *over* it with the same team and bundle ID; do not delete it. Recordings stay |
| "Waits for ..., which has little storage" | Normal. That phone goes first; this one continues when it has caught up |
| Seconds waiting on a phone keep growing | The Wi-Fi is too slow for it. Move it closer to the router or lower its format at the next start |
| "Do not pack up yet" stays | It says which phone is missing. Open DenCam on it within reach of the Wi-Fi |
| "Audacity is not open, or its remote control is off" | Use Audacity 3.7, not 4. Preferences > Modules > mod-script-pipe: Enabled, then close Audacity and open it again. The cameras record anyway |
| "Audacity does not answer" | A window is open in Audacity: an update notice, a question, or the Mac's question about the microphone. Answer it. Studio tries again by itself |
| Audacity hears nothing | Choose the recording device in Audacity. Mac: System Settings > Privacy & Security > Microphone > Audacity on |
| The clean sound is missing for a set | Open Audacity with the same project; Studio fetches it. Or export it and use **Add sound recording** in Sessions. The phones' own sound is in every video |
| The recording in the folder is not found | It must be saved, and the phones must have heard the same music. Or use **Add sound recording** in Sessions |
| A finished file was not made | The reason is in Sessions. The separate files in `Original files` are complete. Free some space and it is made by itself, or press **Make the finished files again** |
| Copying during a recording waits | The phone puts the recording first: it is hot, low on battery, or dropped a frame in the last minute. It continues by itself, at the latest after the stop |
| OBS cannot be reached | OBS open? Tools > WebSocket Server Settings: server on, same port and password. The recording on the phones does not need OBS |
| Shortcut does nothing | Turn it on in Settings. If another program uses the same keys, Studio says so there |
| An editor cannot find the files | Connect the drive under the same name or letter as during the export, or export again |
| Mac asks about the keychain | Always Allow. It is Studio's own key |
| Dim screen will not leave | Hold a finger on it for two seconds. While recording this stops the recording |

Still stuck: Studio > Diagnostics > **Save report**, and on the phone Setup > **Share log**. Neither contains video, keys or pairing codes.
