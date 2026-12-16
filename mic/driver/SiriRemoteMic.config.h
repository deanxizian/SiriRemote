// Fixed product identifiers and the sole 48 kHz stereo input format.
// The unmodified BlackHole reference lives separately under vendor/.
#ifndef SIRI_REMOTE_MIC_CONFIG_H
#define SIRI_REMOTE_MIC_CONFIG_H

#define kDevice_UID              "com.deanxi.siriremote.audio.device.v1"
#define kDevice_ModelUID         "com.deanxi.siriremote.audio.model.v1"
#define kDevice_Name             "Siri Remote Mic"
#define kManufacturer_Name       "SiriRemote"
#define kNumber_Of_Channels      2
#define kSampleRates             48000
// MUST be true or apps that list only "can be the default input" devices (e.g. Typeless) filter the
// mic out of their picker entirely — even though it opens fine by name (that's why ffmpeg saw it but
// GUI apps didn't). A normal built-in mic and other listable virtual mics all report this true.
#define kCanBeDefaultDevice      true
// Left false: a microphone is not the SYSTEM default (that's for UI/alert output); the built-in mic
// reports false here too, and it is not what app input pickers key off.
#define kCanBeDefaultSystemDevice false

#endif /* SIRI_REMOTE_MIC_CONFIG_H */
