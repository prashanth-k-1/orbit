# Orbit protocol (v1)

Both apps follow this exactly. The Mac is the server, the phone is the client.

## Transport
- TCP, port **47823**.
- Mac advertises Bonjour/mDNS service **`_orbit._tcp`**.
- Every frame on the wire: `uint32 big-endian length` + `body`. Max body 2 MiB.

## Pairing QR
```
orbit://pair?v=1&id=<macId>&n=<macName>&p=47823&h=<ip1,ip2>&k=<secret, base64url no padding, 32 bytes>
```
The secret is shown once in the QR and becomes the long-term shared key.

## Handshake
1. Phone → Mac, plaintext frame (raw JSON):
   `{"t":"hello","v":1,"mode":"pair"|"auth","dev":"<phoneId>","name":"<phone name>","nonce":"<16 bytes, base64>"}`
2. Mac picks the secret: the pending QR secret for `pair`, or the stored key for `auth` (dev must match the paired phone).
3. Mac → Phone, plaintext frame:
   `{"t":"hello","v":1,"dev":"<macId>","name":"<mac name>","nonce":"<16 bytes, base64>"}`
4. Both derive 64 bytes: `HKDF-SHA256(ikm=secret, salt=phoneNonce||macNonce, info="orbit v1")`.
   Bytes 0–31 = phone→Mac key, bytes 32–63 = Mac→phone key.
5. Phone sends encrypted `{"t":"auth"}`, Mac replies encrypted `{"t":"auth"}`.
   A wrong key fails the AES-GCM tag check and the connection is closed.

## Encrypted frames
- AES-256-GCM, 16-byte tag appended. Body = `ciphertext || tag`.
- Nonce = 4 zero bytes + 8-byte big-endian counter, starting at 0, one counter per direction.
  The counter is implicit, so replayed or reordered frames fail to decrypt.
- Plaintext first byte is the kind:
  - `0x00` + UTF-8 JSON message
  - `0x01` + 16-byte transfer id (UUID bytes) + file data
  - `0x02` + flags (1 = codec config, 2 = keyframe) + width u16 + height u16 + pts u64 + H.264 Annex-B (phone → Mac)

## Messages (`t`)
| t | Direction | Fields |
|---|---|---|
| `ping` / `pong` | both | – (phone pings every 60 s; idle > 150 s = dead) |
| `status` | phone → Mac | `battery` int, `charging` bool, `name` |
| `hosts` | Mac → phone | `hosts` [ip], `name` (so the phone can reconnect after IP changes) |
| `clip` | both | `text` |
| `url` | both | `url` (opens in browser on Mac / tap-to-open notification on phone) |
| `file_offer` | both | `id` (UUID string), `name`, `size` |
| `file_end` | both | `id` |
| `file_cancel` | both | `id` |
| `notif` | phone → Mac | `key`, `pkg`, `app`, `title`, `text`, `canReply` |
| `notif_removed` | phone → Mac | `key` |
| `notif_reply` | Mac → phone | `key`, `text` |
| `notif_dismiss` | Mac → phone | `key` |
| `ring` / `ring_stop` | Mac → phone | – |
| `unpair` | both | – |
| `mirror_start` | Mac → phone | `max` (longest side in px) |
| `mirror_stop` / `mirror_keyframe` | Mac → phone | – |
| `mirror_state` | phone → Mac | `state` (starting, locked, running, error, stopped), `msg` |
| `unlock` | Mac → phone | `pin` (typed on the lock screen, never stored on the phone) |
| `tap` / `longpress` | Mac → phone | `x`, `y` (0–1 of the screen) |
| `swipe` | Mac → phone | `pts` [[x,y]…], `ms` |
| `key` | Mac → phone | `k`: back, home, recents, notifications, quick, lock |
| `type` | Mac → phone | `text` (inserted at the cursor of the focused field) |
| `backspace` / `enter` | Mac → phone | – |
| `file_offer` `install` | Mac → phone | `true` = Orbit update, installed by the phone |
