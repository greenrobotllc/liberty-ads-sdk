# Rewarded ads protocol (v1)

One client protocol, served by both GreenRobot servers:

- **Liberty Ad Network** (`greenrobotllc/adnetwork`): sells inventory to advertisers and issues ads.
- **GreenRobot Adserver** (`greenrobotllc/adserver`): mediates. A rewarded *zone* holds a
  prioritised waterfall of sources (the Liberty network, the adserver's own house/cross-promo ads,
  and, for iOS/Android only, third-party SDK networks) and returns the first that fills.

An SDK talks to **either** server with the same code: point it at the adserver for mediation,
or straight at the network if you do not run an adserver.

All money is integer **micros of USD** (1 USD = 1,000,000) in the rewarded paths.
All timestamps are ISO 8601 UTC. All bodies are JSON (`Content-Type: application/json`).

## 1. Request an ad

```
GET {base}/api/v1/rewarded/{unit}/ad
```

`{unit}` is the public unit key (`ru_…` on the network, `rz_…` on the adserver). It is not a
secret: it ships inside the game.

| Query | Required | Notes |
| --- | --- | --- |
| `device_id` | yes | Random UUID made by the SDK on first run and kept on the device. Never a hardware id. |
| `platform` | yes | `macos`, `ios`, `ipados`, `catalyst`, `android`, `windows`, `web` |
| `os_version`, `app_version`, `sdk_version` | no | Free text, for reporting. |
| `user_id` | no | The game's own player id, echoed to the server-side callback. ≤ 128 chars. |
| `custom_data` | no | Opaque string echoed to the server-side callback. ≤ 1024 chars. |
| `networks` | no | Comma list of client-side SDK networks this app can run (`admob,applovin`). Adserver only. |
| `exchange` | no | `false` = paid ads only, no ad exchange (§6a). Network only; default `true` here (a game has no waterfall). |

Responses:

- `200` with an **ad** (below), or with a **client instruction** (adserver only, see §5).
- `204` no fill. The SDK reports "no ad available"; the game hides its "watch an ad" button.
- `404` unknown or disabled unit. `422` bad parameters. `429` rate limited (honour `Retry-After`).

```json
{
  "source": "server",
  "ad": {
    "id": "imp_8Q2…",                       // impression id, unique
    "format": "video",                       // "video" | "image"
    "media_url": "https://…/creative.mp4",   // https only
    "media_type": "video/mp4",
    "width": 1920, "height": 1080,
    "duration_seconds": 30,                  // video length; image: how long it shows
    "min_view_seconds": 15,                  // reward requires at least this much viewing
    "headline": "Pirates!",
    "body": "Sail the high seas.",
    "cta": "Play free",
    "icon_url": "https://…/icon.png",        // optional
    "advertiser": "GreenRobot",
    "click_url": "https://net…/api/v1/rewarded/i/{token}/click",
    "start_url": "https://net…/api/v1/rewarded/i/{token}/start",
    "complete_url": "https://net…/api/v1/rewarded/i/{token}/complete",
    "reward": { "type": "coins", "amount": 50 },
    "expires_at": "2026-12-03T18:00:00Z",
    "exchange": false                        // network only; see §6a
  }
}
```

`exchange` is `true` for an ad exchange or self-promotion view (§6a): the SDK shows it and the player
is rewarded exactly as usual; it only means the view earns no money. It may earn exchange credits
instead, but not always: a self-promotion view moves none, and neither does a view whose advertiser
ran out of credits after the fill. Older servers omit it (read as `false`).

The `{token}` in the three URLs is a 256-bit random value (43 base64url characters) bound
server-side to the impression, the unit, the ad and the device id; the client IP is recorded for
fraud review but not enforced, because players switch networks mid-ad. The SDK never builds these URLs itself: it
follows what it was given, so an adserver can hand out an ad whose tracking points at the network.

## 2. Start

`POST start_url` when the first frame is on screen (video playing / image shown). Body:
`{"device_id": "…"}`. Answers `204`. Calling it twice is harmless. An impression is counted here.

## 3. Complete

`POST complete_url` when the viewer has watched at least `min_view_seconds` (the SDK measures
time the ad was actually visible and playing, pausing the clock while the app is in the background).
Body: `{"device_id": "…", "watched_seconds": 17.2}`.

The server grants the reward only if all of these hold, otherwise it answers `409` with
`{"rewarded": false, "reason": "…"}`:

- the token exists, has not expired and has not completed before (single use);
- `start` was called, and the server's own clock shows at least `min_view_seconds − 1` since then;
- `device_id` matches the one the ad was issued to;
- the unit's per-device cap (`rewards_per_device_per_day`, default 20) is not exceeded.

On success:

```json
{
  "rewarded": true,
  "reward": { "type": "coins", "amount": 50 },
  "transaction_id": "txn_…",
  "receipt": "eyJ…payload….sig"
}
```

`receipt` is `base64url(payload_json) + "." + base64url(HMAC-SHA256(unit_secret, payload_b64))`,
payload `{"txn","unit","reward_type","reward_amount","user_id","custom_data","ts"}`. A game with a
backend can verify it with the unit secret; a game without one just grants the reward.

At completion the network bills the advertiser and credits the publisher (see §6).

## 4. Click

`GET click_url` opens in the system browser and answers `302` to the advertiser's stored landing
URL (never a URL taken from the request). Only counted once per impression, only after `start`.

## 5. Adserver client instructions

For networks that only exist as a client SDK on iOS/Android, a zone entry may answer:

```json
{ "source": "client", "network": "admob", "unit_id": "ca-app-pub-…/…", "fallback_url": "…" }
```

It is only returned when the request listed that network in `networks`. The Mac SDK never lists
any, so on macOS the adserver always resolves server-side (network or house ads). If the client
SDK fails to fill, the app may `GET fallback_url` (same as §1, excluding the entry that failed).

## 6. Money (network)

- Advertisers set `bid_cpm_micros` per rewarded campaign: the price per 1,000 *completed* views.
  Cost of one completion = `bid_cpm_micros / 1000` micros.
- Publisher earns `cost × publisher_revenue_share` (config, default 0.70), floored to micros.
- Debit and credit happen in one database transaction with the advertiser row locked; if the
  advertiser's balance cannot cover it the completion still rewards the player (the viewer did
  watch), the campaign is paused, and the shortfall is logged.

## 6a. Ad exchange (network, rewarded)

Members trade rewarded views with exchange **credits** instead of money. Credits are integer micros
(1 credit = 1,000,000), have no cash value and cannot be withdrawn.

- An *exchange campaign* (`funding: credits`) has no bid or budget. A completed view of it on
  **another member's** app costs the advertiser `credits_per_view` (default 1) and earns the app's
  owner `earn_rate` of that (default 0.8); the rest leaves circulation. On the advertiser's **own**
  apps it is free: a studio's games cross-promote each other with no credits at all.
- An exchange campaign only qualifies for other members' apps while its owner can pay for a view.
- Each app chooses its `exchange_mode`: `backfill` (default: exchange ads only when no paid ad fills),
  `always` (exchange and paid ads in one weighted draw) or `off` (paid only).
- Who gets exchange ads: a game asking the network directly (§1) does unless it sends `exchange=false`.
  An adserver (§8) only does when it sends `"exchange": true`; without the flag it gets paid ads only,
  so an adserver that predates the exchange never has an exchange fill stop its waterfall before a
  paid source further down. The GreenRobot adserver sends the flag per Liberty source
  ("Allow exchange ads").
- Settlement happens at completion like money: if the advertiser ran out of credits after the fill,
  the player is still rewarded and nothing moves.
- New members get one-time starter credits (default 100) when their first app is approved; network
  admins can grant or revoke credits.

## 7. Server-side verification (optional, per unit)

If the publisher sets a callback URL on the unit, the issuing server calls it after a successful
completion (queued, retried with backoff up to 24h):

```
GET {callback_url}?ad_network=liberty&ad_unit={unit}&reward_type=coins&reward_amount=50
    &timestamp=1764787200&transaction_id=txn_…&user_id=…&custom_data=…&key_id=1&signature=…
```

`signature` = hex HMAC-SHA256 over the query string *before* `&signature=` (parameters in the
order above), keyed with the unit's secret. A callback answering 2xx is done.

## 8. Mediation (adserver → network)

```
POST {ADNETWORK_URL}/api/v1/mediation/rewarded/{network_unit}/ad
Authorization: Bearer {publisher API key}
{ "device_id", "platform", "os_version", "app_version", "sdk_version", "user_id",
  "custom_data", "client_ip", "user_agent", "exchange"? }
```

`exchange` (§6a) defaults to `false` on this route: send `true` to accept exchange ads.

Same responses as §1. The network trusts `client_ip`/`user_agent` only on this authenticated
route (for geo targeting and fraud checks), checks that the unit belongs to the key's publisher,
and answers within 1.5 s or the adserver moves to the next source in the waterfall.

The adserver also uses the same key for:

- `GET {ADNETWORK_URL}/api/v1/publisher/units`: the publisher's ad units, so an admin picks them
  from a list instead of copying ids:

  ```json
  { "units": [ { "key": "ru_…", "name": "Mac gold", "format": "rewarded", "site": "Pirates",
                 "platform": "macos", "approved": true, "reward_type": "coins", "reward_amount": 50 },
               { "key": "42", "name": "Footer", "format": "banner", "site": "Blog", "platform": "web" } ] }
  ```

  `approved` is false while the network's admin has not yet approved the site; such units get no ads.

- `GET {ADNETWORK_URL}/api/v1/publisher/report?date=YYYY-MM-DD` (UTC day): per rewarded unit,
  imported hourly to drive eCPM-ordered waterfalls:

  ```json
  { "date": "2026-12-03",
    "units": [ { "key": "ru_…", "requests": 120, "fills": 100, "starts": 95, "completions": 80,
                 "clicks": 4, "revenue_micros": 1200000, "exchange_fills": 20,
                 "credits_earned_micros": 8000000 } ] }
  ```

  `revenue_micros` is the publisher's share. `exchange_fills` (included in `fills`) earned no money,
  so leave them out of eCPM; `credits_earned_micros` is what the unit earned in exchange credits (§6a).

## 9. Connect and app setup (adserver → network)

An adserver gets its publisher token without copied keys, OAuth 2 authorization-code style with PKCE:

1. The adserver keeps a random `state` and `code_verifier` (43–128 chars) and sends the admin's browser to
   `GET {network}/connect/authorize?client_name=…&redirect_uri=…&state=…&code_challenge=BASE64URL(SHA256(verifier))&code_challenge_method=S256`.
   `redirect_uri` must be https (plain http only for localhost / `*.test`).
2. The publisher signs in or signs up on the network and approves (or cancels). The network redirects to
   `redirect_uri?code=…&state=…` (or `?error=access_denied&state=…`). Codes are single use and expire after 10 minutes.
3. The adserver checks `state` and calls `POST {network}/api/v1/connect/token` with
   `{"code", "redirect_uri", "code_verifier"}` → `{"access_token": "lat_…", "token_type": "Bearer", "publisher": {"name", "email"}, "network": {"name", "url"}}`.
4. `DELETE {network}/api/v1/connect/token` with that token revokes it (adserver *Disconnect*). The publisher can also
   revoke it on the network's Account page.

With the token (`Authorization: Bearer lat_…`):

- `GET /api/v1/publisher/me` → `{"publisher", "network", "platforms": {"macos": "macOS", …},
  "exchange": {"credit_micros", "modes": ["backfill", "always", "off"]}}`
- `GET /api/v1/publisher/sites` → `{"sites": [{"id", "name", "url", "platform", "approval_status", "units": [unit…]}]}`
- `POST /api/v1/publisher/sites` `{"name", "url", "platform", "exchange_mode"?}` → `201 {"site": …}` (`approval_status` is `pending`
  until the network's admin approves it, unless the network auto-approves)
- `POST /api/v1/publisher/sites/{id}/units` `{"name", "format": "rewarded", "reward_type", "reward_amount",
  "rewards_per_device_per_day", "callback_url"?}` → `201 {"unit": {"key": "ru_…", "callback_secret": "…", …}}`
  (`callback_secret` verifies §3 receipts and §7 callbacks; it is only returned here, once)

Validation errors are `422 {"message", "errors": {field: [messages]}}`.

