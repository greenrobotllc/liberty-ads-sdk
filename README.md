# LibertyAds: rewarded ads for macOS, iOS and web games

Client SDKs for rewarded ads served by the open-source
[GreenRobot Adserver](https://github.com/greenrobotllc/adserver) (mediation) and
[Liberty Ad Network](https://github.com/greenrobotllc/adnetwork). The player opts in, watches a
video or image ad, and the server confirms the reward. No tracking, no advertising identifier,
no third-party SDKs.

| | Native (Swift) | Web (JavaScript) |
| --- | --- | --- |
| For | SwiftUI, AppKit, SpriteKit, SceneKit, Metal games | three.js / Capacitor games (incl. Mac Catalyst), WebView2, browsers |
| Platforms | macOS 14+, Mac Catalyst 17+, iOS 17+, visionOS 1+ | anything with `fetch` and `<video>` |
| Package | Swift Package `LibertyAds` | `@greenrobot/liberty-ads` (one ES module) |

The wire protocol both use is [docs/PROTOCOL.md](docs/PROTOCOL.md).

| The JavaScript overlay | SwiftUI (macOS) |
| --- | --- |
| ![Web overlay](docs/images/web-overlay.png) | ![SwiftUI](docs/images/swiftui-image-ad.png) |

The ad covers the game with an *Ad* badge, a countdown to the reward, mute and close buttons and the advertiser's
call to action; closing early asks first, and an end card follows the video.

## Try it in two minutes

With [adserver](https://github.com/greenrobotllc/adserver), [adnetwork](https://github.com/greenrobotllc/adnetwork)
and [ad-stack](https://github.com/greenrobotllc/ad-stack) checked out next to this repository:

```bash
../ad-stack/scripts/dev.sh                     # both servers, connected, with demo ads; prints a zone key
python3 -m http.server 8003                    # in this repository, another terminal
open "http://127.0.0.1:8003/examples/web/index.html?server=http://127.0.0.1:8002&unit=rz_…"
```

## Swift

Add the package (Xcode › File › Add Package Dependencies…, or a local path while developing),
then:

```swift
import LibertyAds

// Once, at launch. Point it at your adserver (or straight at the network).
LibertyAds.configure(serverURL: URL(string: "https://ads.example.com")!)

let rewarded = RewardedAd(unitID: "rz_xxxxxxxx", userID: player.id)

// Ahead of time, e.g. when the level ends:
do { try await rewarded.load() } catch RewardedAdError.noFill { hideWatchAdButton() }

// When the player taps "Watch an ad for 50 coins":
game.isPaused = true                       // and pause your audio
switch try await rewarded.present() {      // covers the key window; Esc / ✕ to close
case .rewarded(let reward): coins += reward.amount
case .dismissedEarly, .notRewarded: break
}
game.isPaused = false
try? await rewarded.load()                 // one RewardedAd instance per showing
```

SwiftUI:

```swift
.rewardedAd(rewarded, isPresented: $showAd) { result in
    if case .success(.rewarded(let reward)) = result { coins += reward.amount }
}
```

On macOS the ad is an overlay inside your game's window, so it works in full screen and above
SpriteKit, SceneKit, Metal and web views. If your game captures the mouse pointer, release it
before `present()`. Pass `present(in: window)` (macOS) or `present(in: viewController)` (iOS) to
choose where it shows.

The package ships a `PrivacyInfo.xcprivacy` declaring what it collects: a random per-install id
(not linked to the user, not used for tracking) and ad interaction data. Reflect that in your
App Store privacy answers.

## JavaScript

```js
import { RewardedAd } from '@greenrobot/liberty-ads';

const ad = new RewardedAd({ serverURL: 'https://ads.example.com', unitID: 'rz_xxxxxxxx' });
try { await ad.load(); } catch (e) { if (e.code === 'no_fill') hideWatchAdButton(); }

button.onclick = async () => {            // from a click, so the video may play with sound
  pauseGame();
  const result = await ad.show();
  if (result.rewarded) coins += result.reward.amount;
  resumeGame();
  ad.load().catch(() => {});
};
```

In a Capacitor app, pass `openURL` to open the advertiser's page in the system browser
(e.g. `openURL: (url) => Browser.open({ url })`).

## Rewards your server can trust (optional)

Set a callback URL on the ad unit (network) or zone (adserver). After every completed view the
server calls it with an HMAC-SHA256 signature (PROTOCOL.md §7); grant the reward there instead of
in the client. The client also receives a signed `receipt` and a `transactionID` for de-duplication.

## Development

```bash
swift test                 # Swift unit tests
npm test                   # JavaScript unit tests
# Live check against running servers:
LIBERTY_E2E_SERVER=http://127.0.0.1:8002 LIBERTY_E2E_UNIT=rz_… swift test --filter LiveServerTests
```

`examples/web/index.html` is a tiny "watch an ad for gold" page: serve the repository with any static
server and open `examples/web/index.html?server=<adserver or network URL>&unit=<rz_… or ru_…>`.

Point `serverURL` at `http://localhost:8000` (or any `*.test` host) while developing; every other
host must be HTTPS.

## License

MIT. The servers it talks to ([adserver](https://github.com/greenrobotllc/adserver), [adnetwork](https://github.com/greenrobotllc/adnetwork)) are GPL-3.0; this SDK is MIT so it can ship inside closed-source games.
