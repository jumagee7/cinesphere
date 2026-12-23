# Cinesphere 1.0.31

## What's new

- Chromecast device discovery and connection from the home screen.
- Cast provider streams through a temporary authenticated LAN relay, including HLS playlists, segments, audio tracks, and supported request headers.
- Cast supported local downloads with seeking, including Android shared-storage downloads.
- Keep Chromecast Cast separate from the existing Play on TV feature.
- Replace the custom HLS-to-MP4 export path with FFmpegKitNext stream-copy remuxing and output validation.

## Compatibility

- Android 7.0 (API 24) or newer is required by the FFmpegKitNext Android bundle.
- Chromecast playback depends on receiver support for the media container and codecs. DRM-protected media is not supported by the relay.
