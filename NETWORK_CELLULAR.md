# Cellular networks

Phones, cells and a network's core, on top of the network stack described in `NETWORK_STACK.md`: what the design asked
for, and the cellular layer as it was built. This was §11 of that document; references to its other sections say so.

The cellular layer turns pocket computers into phones that keep a network address and open connections while moving
between towers. It follows LTE's structure, simplified.

## Roles

| Role | LTE equivalent | Runs on |
|---|---|---|
| Phone | User equipment | A pocket computer with a wireless modem |
| Cell | eNodeB | A tower computer with a wireless modem, plus a backhaul link |
| Controller | MME | A core computer: attach, authentication, handover, paging |
| Subscriber database | HSS | A core computer: subscribers' public keys and numbers |
| Gateway | S-GW / P-GW | A core computer: phones' addresses, and the link to the rest of the network |

A small operator runs the controller, database and gateway on one core computer. Cells, core computers and routers
must keep running when nobody is nearby, so they call `os.setKeepLoaded(true)` (see
[RADIO_PROPAGATION.md](RADIO_PROPAGATION.md#keeping-computers-running)). That loads only the computer's chunk and the
eight around it, and the radio model sees buildings beyond those as solid rock up to their roofs while nobody is near.
So a cell's antenna belongs above the roofs around it, as a real one's does (see
[the limitations](RADIO_PROPAGATION.md#6-limitations-and-future-work)). The `service` program lists the cell, core and phone
with the computer's other services (see [NETWORK_STACK.md](NETWORK_STACK.md#services)), and starts and stops them.

## Radio

- All cellular radio traffic uses the low band, for range. (As built, cells use LTE's bands instead: see "Carriers".)
- Cells broadcast system information on control channel 1001 every second. This is what `beacon.lua` does today.
- Everything else goes between a phone and its cell over the link layer's unicast channels, as frames of type `cell`.

System information is signed, so a rogue tower can't lure phones:

```lua
{ op = "sib", network = "ACME", cell = 12, area = 3, load = 0.4, time = ..., cert = ..., sig = ... }
```

`cell` is the tower's computer ID, `area` its tracking area (see idle mode below), and `load` how busy it is. Each cell
signs with its own enclave key. `cert` is that key's certificate, signed by the operator, and phones check it against
the operator's public key from their SIM. The operator's private key stays in the core computer's enclave, so
no cell holds it.

## Choosing a cell

- A phone tracks each cell's signal strength as a moving average over the last three beacons. `signal.lua` already shows
  this.
- It camps on the strongest cell of its own network, or of a network it may roam on.
- It switches only when another cell is at least 3 dB stronger for at least two seconds, so it doesn't flap between two
  cells of similar strength.
- Below −100 dBm it has no service.

## Subscribers and SIMs

A phone's SIM is an X25519 key named `sim` in its enclave. Unlike LTE, where the phone and network share a secret, the
operator only ever learns the phone's **public** key. Neither a hacked phone nor a stolen subscriber database can clone a
subscription.

- **The subscriber database** holds each subscriber's ID (`ACME-0042`), phone number and SIM public key.
- **The phone** keeps public information in `/.net/sim`: the operator's name and public keys, and its own subscriber ID
  and number.

## Activation

Phones are activated over the air, anywhere in range of the network, with a code from the network's administrator.
Activation is part of the cellular protocol, alongside attaching.

1. **The administrator creates a subscription** on the core computer (`cellctl add`). It returns an activation code
   such as `7Q2M-K4XD-9PRB-T6WN-HJ3C`, in Crockford base32 so there are no ambiguous characters.
   - The first group identifies the pending subscription.
   - The other four groups, 80 random bits, are the secret.
   - The code works once and expires after a day.

   The administrator passes the code on however they like: in chat, or in a book.
2. **The player runs `cell activate`** on the phone. It lists the networks it can hear; the player picks one and types
   the code. The phone creates its SIM key in its enclave, with the PIN flag if the player wants a SIM PIN
   (NETWORK_STACK.md §9).
3. **The phone sends `activate {tag, handshake}`** to a cell of that network, which relays it to the controller. `tag`
   is the code's first group. The handshake is `Noise_XXpsk3_25519_ChaChaPoly_SHA256`, with a pre-shared key derived
   from the code's secret. Both sides send their long-term public keys: the phone's SIM key, and the operator's key.
   The handshake only succeeds if both knew the code.
4. **The controller records** the phone's SIM public key in the subscription and marks the code as used. It then sends
   an encrypted `activate_accept` with the subscriber ID, phone number and the operator's public keys.
5. **The phone trusts the operator's keys** only once that encrypted reply arrives, since only someone who knew the
   code could have produced it. It stores them in `/.net/sim` and attaches as usual.

Only the code is secret, and it's never sent:

- **Rogue towers:** an unactivated phone can't check beacon signatures yet, so a rogue tower can pose as the network.
  It still can't complete the handshake without the code, so the phone just gives up.
- **Guessing offline:** Noise's pre-shared keys aren't a password-based key exchange. A rogue tower that runs the
  handshake with a phone can test guesses at the code offline. That's why the secret is 80 random bits rather than a
  short PIN: far too many to try.
- **Guessing online:** the controller cancels a code after a few failed attempts.
- **Moving to a new phone:** the administrator issues a new code for the same subscription. Activating it replaces the
  SIM key, and the old phone loses service, as when moving an eSIM.

## Attaching

Attaching is a `Noise_IK_25519_ChaChaPoly_SHA256` handshake between the phone and the controller, relayed by the cell.
The phone knows the controller's public key from its SIM, so this takes one round trip:

1. The phone sends `attach {network, handshake}` to the cell. Its own public key is encrypted inside the handshake,
   so eavesdroppers can't tell who is attaching. The cell passes it to the controller over the backhaul, on a secure
   connection.
2. The controller answers, learning the phone's public key from the handshake. Unknown or barred keys are rejected.
3. Both sides now share session keys with forward secrecy. The phone confirms with an encrypted `attach_complete`.
   Those keys depend on the phone's private key (its side of the exchange ran in its enclave), so this proves the phone
   is really there. Until then the controller allocates nothing, because the first handshake message alone could be a
   recording.
4. The controller derives a key for this cell from the handshake and the cell's ID, and sends it to the cell. The phone
   derives the same key.
5. The gateway gives the phone an address from the operator's prefix and sets up a tunnel to the cell. The cell sends
   the phone its address and DNS servers in an encrypted `attach_accept`.

A recorded attach can't be used to get in: the session keys also depend on fresh ephemeral keys that only the real
phone has.

From then on, frames between the phone and its cell carry encrypted packets:

```lua
{ op = "data", ctr = 812, ct = crypto.seal(cellKey, nonce(direction, ctr), net.codec.encode(packet)) }
```

Counters come from real time, as encrypted links' do (NETWORK_STACK.md): `os.epoch("utc")` in milliseconds, times 1024.
A phone which moves from one cell to another and back shares the same key with the first cell both times, so counters
which started again from one would seal different frames with the same nonce. The receiver remembers the last five
seconds' frames, rather than requiring counters to increase: radio frames can arrive out of order, for example when a
phone moves while a link is being evaluated. It refuses frames sealed more than five seconds before it was made, which
are from an earlier stay, and frames more than a minute from now.

## Getting packets to a moving phone

The phone treats its cell as a point-to-point link with a default route through it.

- **Uplink:** phone → cell (radio, encrypted) → tunnel → gateway → routed normally.
- **Downlink:** the gateway advertises the operator's prefix with RIP, so packets for phones reach it. It looks up each
  phone's current cell and sends the packet down that cell's tunnel.
- **Tunnels** are datagrams on port 2152 between gateway and cell, carrying `{teid = <tunnel ID>, packet = <inner
  packet>}`, like LTE's GTP-U.

Because only the gateway knows where a phone is, its address never changes and its connections survive moving between
cells.

## Handover

When cells can reach each other over the backhaul:

1. A connected phone reports measurements to its cell every two seconds, or at once when a neighbour becomes 3 dB
   stronger.
2. The serving cell sends a `handover_request` to the target cell, with the phone's context and a key derived for the
   target.
3. The target accepts.
4. The serving cell sends the phone a `handover_command` and forwards any downlink packets that still reach it to the
   target.
5. The phone switches cells and sends `handover_confirm` to the target, encrypted with the new key.
6. The target asks the controller to switch the path. The gateway moves the tunnel to the target and sends an end
   marker to the old cell.

The phone's connections continue. A few messages may be delayed, and the connection layer retransmits any that were
lost.

Without a backhaul path between cells, the phone attaches again through the new cell. The gateway still holds its
session, so it keeps its address.

## Idle mode and paging (later)

After 30 seconds without traffic, a cell drops a phone's radio context. The phone stays registered with its tracking
area and keeps its address. When data arrives for it, the controller pages it on the control channel of every cell in
that area. The phone reconnects with a fresh one-round-trip handshake. This saves towers work and makes
"no service" behave realistically.

## Backhaul

Cells are ordinary hosts on the network stack. Backhaul can be:
- wired, where cells are close
- point-to-point low-band radio links between tall towers, which the radio model rewards for height and line of sight
- ender modems, which can hop through the Nether, covering eight times the distance (NETWORK_STACK.md §12)

Backhaul traffic uses secure connections or an encrypted link, because it may cross radio.

## Services

- **Messages (SMS):** a store-and-forward server in the core, addressed by phone number. Messages wait until the phone is
  reachable.
- **Directory:** numbers in DNS, such as `0042.tel.acme`.
- **Data:** any program on the network stack.
- **Audio:** DFPWM audio streamed over a connection to pocket computers with speakers. CC has no microphone, so there
  are no voice calls.
- **Cell broadcast:** alerts on the control channel to every phone in an area.

## Roaming and rogue towers

- **Roaming:** a phone may attach to another operator's cells if its SIM allows. The visited network passes the
  handshake to the phone's home controller, named in the attach request, over a secure connection. The home controller
  completes it and sends back the cell key. Traffic goes through the home gateway.
- **Rogue towers** can't complete the handshake without the operator's private key, and phones ignore beacons without a
  valid certificate. Jamming isn't possible in the radio model.

## As built (phase 6)

The modules are `cc.internal.net.cell.common`, `phone`, `tower`, `core`, `core_service` and `cell_service`, and the
programs `cell` (phones), `celld` (cells, in place of `beacon.lua`) and `cellcore` (the core). Where they differ from
the design above:

- **Carriers** (version 4 of the protocols). Cells and phones use LTE's paired bands (NETWORK_STACK.md, Channels): a
  network's cells are on its carriers, 5 MHz blocks of a band, named like `b20/1` (band 20's first, 791–796 MHz down
  and 832–837 MHz up), as many of the 61 as it holds (`cellcore spectrum b20/1 b3/2`, or ticked in the core's menu): more
  than any one site serves, as a real network's are, since each site serves only those it asks for, up to 8. A new network has none, and
  its cells are off the air until its administrator chooses some. A cell is on one carrier, which its first core picks when it connects, in the band it asks for
  (`celld set band b3`), whichever of the network's carriers there has fewest cells; with no band asked for, whichever
  of all the network's carriers has fewest cells. A cell which also serves another network keeps its carrier, telling
  that core which it is, and that core takes it as it is. A cell is one carrier: a site with several bands has a
  cell for each, as an LTE site has a cell for each carrier, which one computer can run (below).
  - **Sites with several bands** (version 5 of the protocols). One computer may run a cell on each of several
    carriers: `celld set band b20 b3` for a cell in band 20, which reaches far, and one in band 3, with room for many
    phones. A band may come several times, for a cell on each of several of its carriers, and a carrier may be named
    (`celld set band b20 b3/1 b3/2`); a computer has at most 8 cells, and one on a carrier.
    - **Each is a cell of its own.** The computer's first cell (on what it named first) has the computer's ID, as
      every cell always did. Each further one has an ID made from the computer's ID and its carrier's beacon channel
      (beacon × 2³¹ + computer, so above every computer's ID; `cellcore` and `cell` show it as `12 b3/1`), which
      its frames are from and to, its system information says, its certificate names and its key with a phone is
      made from. So nothing changed on the air, and a phone which knows nothing of this takes each as a cell like any
      other. The network stack lets an interface have an ID of its own for this: the cells share the computer's
      modem, each with an interface (`cell.tower`, `cell.tower.b3/1`) listening on its own uplink channel, and the
      tunnels' port, where each cell's tunnel has a key of its own.
    - **Standing by.** A cell which gets its first core (`celld add`) doesn't go on the air by itself: where it
      sends, and how far that reaches, is for whoever sets it up to decide. It connects to the core, which must
      allow it, and says it's standing by; the core gives it no carrier, tells it which carriers the network has, and
      lists it for the administrator as let in but choosing its bands. `celld` shows the carriers; `celld set band
      ...` (or `celld confirm`, for the bands as set, or any) confirms them, and the cell connects again and is
      placed. Nothing was on the air until then, so no phone found it. Cells set up earlier, or started by a program
      (`net.cell.startCell` with a core), never stand by; an older core places a standing-by cell at once, which
      still sends nothing until it's confirmed.
    - **Following the network's carriers.** The core tells its cells, and those which wait, whenever its carriers
      change. A cell which waited connects again once there's a carrier for something it wants, and so does one with
      something left out. A cell on a carrier which none of the cores it's connected to has any more stops all the
      computer's cells and connects to each core again, to be placed afresh (its phones find it again where it now
      is). A network left with no carriers has every cell off the air, waiting.
    - **Override.** `celld set override on` (or the menu, which first warns that it may violate network assignment
      agreements) lets a cell be on carriers its cores don't offer: it says so as it connects, and a core puts what
      it wants and the network has no carrier for on the carrier it names, or whichever of the band's has fewest
      cells. The core's log and its cells list say which carriers aren't the network's. Turned off again, the cell
      leaves them.
    - **Power** is the modem's, so one for all of a computer's cells (`celld set power`). Lower bands still reach
      further at the same power, which is what makes one band the coverage and the other the capacity.
    - **The core** is told what the computer wants when it connects (`bands`, besides the one `band` a cell always
      said), and puts a cell on each: the carrier named, or whichever of the band's has fewest cells and none of this
      computer's. What the network has no carrier for is left out, and said (`celld` shows it). A computer with
      nothing left isn't refused: it waits, as one which stands by does, and is listed as off the air with why. The
      one connection carries every cell's control messages: those about a cell other
      than the computer's first say which (`at`). To the core's own bookkeeping each is a cell (a certificate, a
      tunnel key, phones' sessions and handovers by its ID); only what's about the computer goes by the computer's ID
      (the relays in a cell's path, and whether a phone would be using a cell behind itself).
    - **Sharing.** The first core a computer reaches places its cells, and it tells the others where they are, as a
      shared cell always did: every network it serves is on each of its cells. If a later core has a carrier for
      something the first had none for, the computer starts that cell too, and connects again at once to the cores
      which hadn't heard of it. Each cell's system information names, for each network, the carriers of the
      computer's other cells which serve it, besides the network's own: a shared computer's cells may be on carriers
      which aren't that network's, and its phones should listen for them without waiting for their next listen on
      every carrier.
    - **Older versions.** An older core gives a computer one cell (in the first band it named), and an older cell
      asks for one: each is as it was. Phones need nothing new.
    - **Handover** between a site's bands is a handover like any other, through the core, between two cells which
      happen to share a computer: the phone's rule for bands (below) decides when.
    - **Positions.** A computer's cells all say where the computer is, and a phone working out where it is takes
      cells at one place as one place, heard more often: they neither help nor mislead.
  - **Channels.** A cell sends its system information on its carrier's beacon channel (the middle of the block) and
    listens on an uplink channel of its own, which the core picks and its system information names (a carrier has
    50: with more cells on one, some share, and hear each other's phones). Each phone attached
    to it gets a downlink channel of its own, the first which no other phone there has (with more than 49 phones,
    some share). The cell sends a phone's frames on the beacon channel until the phone says, sealed, that it listens
    on its own channel (it says so when it hears it, and in each packet, message and check that the cell still knows
    it), and after a phone starts attaching again. So phones aren't woken by each other's packets, nor cells by each other's system
    information, and the server isn't kept busy working out those links.
  - **Listening.** A phone which is searching (or activating) listens on every carrier's beacon channel: 61, under a
    modem's 128. Attached, it camps: it listens on its cell's carrier, the carriers its own network (and those it treats as home, its
    cell's network, and partners' while roaming) were heard naming in the last five minutes, and its own downlink
    channel; and on every carrier for five seconds each minute, to find other networks and new carriers. Two networks
    on the same carrier hear each other's cells, so neighbouring networks should be given different ones.
  - **Bands.** Where cells on several bands will do, a phone uses the highest band whose cell is at least −70 dBm
    (higher bands have more room for phones, lower ones reach further), and otherwise the strongest. Attached, it
    moves up a band once the higher band's cell is 3 dB above that, and down only once its own cell is 3 dB below it
    and another is 3 dB stronger, so it doesn't go back and forth at the edge. That's where the status bar shows
    full bars, 30 dB above what's too weak to use: a higher band fades fast behind a wall, and a phone which stayed
    on a far cell there until it was nearly gone (as it did, down to −95 dBm) lost it walking past a building,
    where it's now handed down a band in good time, and prefers the cell beside it to begin with. A site with several bands has a cell
    for each, on one computer or several.
  - **System information** names, for each network, the carriers its cells use, so a phone listens for all of them
    as soon as it hears one cell (as LTE's SIB5 does), and says how often it's sent. Cells send it every 2 seconds
    unless the network's core says otherwise (`cellcore beacon 3`, 0.5 to 10 seconds) or the cell does
    (`celld set interval 4`), starting at a random moment so cells which start together don't send together.
    A phone takes its cell to have gone quiet after one and a half intervals of silence (but never less than two
    seconds), and to be gone after three (but never less than four seconds) if another cell will do, or after 20
    seconds if none will (see *Losing the cell for a while*). It hands over after a stronger cell has been so for an
    interval (but never less than two seconds). Anything sealed from a phone's own cell counts as hearing it, and its
    signal too.
  - **Positions.** A cell may say where it is (`celld set pos 120 70 -340`: its computer's block position), in its
    signed system information. A phone keeps how far away each such cell was when it last heard it (the distance a
    modem message has, as GPS uses) and works out where it is from them (`cell locate`, `net.cell.locate()`), with
    the solver GPS uses (`cc.internal.locate`): the cells whose system information checked out (its own network's,
    and partners') if they're enough, otherwise any, which anyone could fake. `net.cell.fixes()` gives what it
    works from, and `gps.locate(timeout, debug, true)` (`gps locate cells`) adds that to what GPS's hosts say, by the
    same rule: one satellite's hosts are all in much the same direction, which finds a computer on the move poorly, and
    cells on the ground are what's missing. A phone which stays put is found
    exactly. One which moves heard each cell at another time, from somewhere else, so it keeps each cell's distances
    of the last 10 seconds (up to 8, from system information and, for its own cell, from what it sends, no closer
    than 0.4 seconds apart), and from 8 or more of at least 4 cells works out how it's moving as well as where it is:
    exactly, if it went steadily in a straight line. The error allows for a turn since the third newest cell it heard
    (up to twice its speed for that long), and for how badly the distances fit (as for one turned earlier). With too
    few distances for that, each may be off by its speed (from a cell's two newest distances) times its age. Cells at
    much the same height, seen from far away, say little about the phone's height; cells all at one height can't say
    which side of them it is.
  - **Power.** Phones send with 23 dBm unless told otherwise (`cell power`, or Advanced settings in the menus;
    `net.cell.setPower`): as much as a pocket computer may, whatever the computer is. Cells send with 30 dBm unless
    told otherwise (`celld set power`): cells hear 7 dB better than pocket computers and turtles do (−100 dBm against
    −93), so a cell 7 dB stronger than its phones is heard as far away as it hears them. A stronger cell is heard
    where its phones can't answer it. The power is the modem's, set again whenever the modem is replaced: a relay's
    phone sends with its cell's.
  - **Cells which only carry messages** (`celld set service sms`, or `service = "sms"` in `net.cell.startCell`'s settings)
    are for when nothing better will do: a satellite (up high, strong, sending system information every 10 seconds),
    for off-grid or emergency messages. The cell says so in its signed system information, carries its phones'
    messages, and drops their packets both ways; a phone on it has no default route, so programs hear at once that
    there's no way out, and the status bar shows `SMS` before the signal, ahead of any `R` (`SMS R [||..]`;
    `net.cell.info().messages_only`), and `cell monitor` `[SMS]` after the cell's network.
    Phones rank such cells after full ones: their own network's after their partners' full cells, other networks'
    after every full cell, even of networks they don't know. Just started, a phone waits to have heard every cell
    around before settling on one. On one, it listens for its partners' cells too, and moves off as soon as a full
    cell will do, however weak: within its network by a handover, otherwise by attaching again after 5 seconds
    (`service` in its events). It's never handed over from a full cell to one which only carries messages: it
    attaches to one once its full cell is gone. A phone told to use a network (`cell network`) stays on it.
  - **Without a SIM**, a computer listens for cells once told to (`cell on`, or `net.cell.setEnabled(true)`), from
    when it starts too, until `cell off`; `/.net/phone` keeps that, even while there's no modem. It never sends. It
    camps as an attached phone does, listening on every carrier for five seconds first and each minute, and otherwise
    on the carriers every network was heard naming lately, so it hears every cell around. The status bar says
    `No SIM`, with the strongest cell's signal, of any network (`net.cell.info().strongest`); `cell status` names that
    cell, and `cell monitor` shows it in place of the one in use. It can say where it is (`cell locate`), from any cells
    which say where they are, as none can be checked without a SIM. Activating on a network it hasn't heard lately
    listens on every carrier first: until it has for three seconds, it says there's no cell of that network in range,
    and the `cell` program asks again. (Later, cell broadcast: messages from a cell to every phone around, SIM or
    not.)
- **System information** goes out as a link-layer `cell` frame on the cell's carrier's beacon channel. A cell's
  certificate is issued by the core when the cell connects, for the cell's own Ed25519 key (`cell.tower` in its
  enclave), signed by the operator's (`cell.signing`). Version 4 signs the cell's uplink channel, its interval and each
  network's carriers too, and the cell's position if it has one (three whole numbers), and whether the cell only carries
  messages; a phone ignores system information without a fit uplink channel and interval. Version 6 signs the site's
  name too, if it has one (`celld set name HILL-1`: 1 to 8 printable characters, not starting or ending with a space),
  which `cell monitor` shows with the cell. A name says nothing about whose a cell is: anyone can give one any name.
  Version 7 lets a network's name be up to 32 printable characters (letters, digits, spaces and punctuation, but no
  double quotes, which the shell keeps a name with spaces together with), not starting or ending with a space, where it
  was letters, digits and dashes. Cores refuse a name with spaces at its ends; phones read one without them, in system
  information and when they're told to use or activate on a network, so a cell can't name a network which only looks
  like another (it names that network, and isn't signed for it). Older phones don't take a name with spaces or
  punctuation for a network's, so they say the network is newer than they are.
  Version 8 lets each network's part say the network's time zone (`tz`, in minutes ahead of UTC: whole quarter hours
  from UTC-12:00 to UTC+14:00, as the real world's are), signed with the rest of that part. Older phones don't
  believe the system information of a network which says one (they check the rest without it); a network which says
  none sends what it always did.
- **Time zones.** A world which is the Earth (Tellus) shifts each player's day by their longitude, as the sun does,
  while `os.time` gives the world's own clock, which is the time at 0°. So a computer has a time zone (`os.setTimeZone`,
  kept in the `os.time_zone` setting), in hours, which shifts its in-game clock: `os.time`, `os.day`, `os.epoch` and
  `os.setAlarm`, for `"ingame"` (or nothing), together, so they agree at midnight. Real time and `os.date` aren't
  shifted. As phones take the time zone from their network (LTE's NITZ), a network's administrator sets its time zone
  (`cellcore timezone UTC+1`, or Network settings in its menu, from a list of the world's time zones), which its core
  tells its cells (when they join, and at once when it changes) and they say, per network, in their system
  information: a cell which several networks share says each one's. A phone takes the time zone of the network it's
  attached through (its own, or one it roams on), from its cell, if that cell's system information for that network
  checked out: anyone could say any time zone, and a network whose cells can't be checked gives none. It sets the
  computer's time zone each time it attaches or moves to another cell where its network says one, and whenever it
  says another; where it says none, the time zone stays as it was. Unless told not to: `cell timezone <offset>`, or
  turning off "Set time zone automatically" under Advanced settings, Time zone, keeps the time zone as it's set (by
  hand, from the list there, or with `os.setTimeZone`), until `cell timezone auto` (`net.cell.setAutoTimeZone`).
  Alarms already set go off when they were set to, by the old time zone.
- **Signing and checking system information less often:** a phone used to check every cell's signature each time it
  heard it, which on a busy server was most of what computers spent on cryptography. A cell now sends the same signed
  system information, byte for byte, until something in it other than the time changes (its load, a certificate, a
  path, carriers, its settings) or what it signed is 10 seconds old (`SIB_RESIGN`). A phone keeps, with each
  certificate that checked out, the last system information which checked out under it, and skips the signature check
  only for exactly the same bytes with exactly the same signature. Anything else, even only a later time or another
  load, is checked as before, so this lets no one say anything a cell didn't sign. A recording is still believed for 30
  seconds after it was signed, as before; and since a cell's last system information before it stops may now be up
  to 10 seconds old, a recording of it is believed for up to 10 seconds less than before.
- **`cell` frames aren't sealed** on interfaces with a passphrase: they protect themselves. System information is
  signed, handshakes are Noise, and everything else is sealed with the key a phone shares with its cell.
- **Cell keys** are an HMAC of the attach handshake's chaining key and the cell's ID, which the phone and the core both
  know. Messages between a phone and its cell carry a counter from real time, and the receiver remembers the last five
  seconds' messages to refuse replays.
- **Backhaul:** cells reach the core by any route, with a secure connection to port 2123 for control messages. Tunnels
  are datagrams between ports 2152 (the gateway) and 2153 (cells, so a computer can be a cell and the core), sealed
  with a random key the core makes each time a cell joins and sends it over the secure connection, with a replay
  window. (It was once derived from the cell's ID, so a cell which reconnected sealed with the same key and counters
  starting again, and packets from before could be replayed.) Packets travel inside them encoded as bytes. A cell
  takes tunnel datagrams from any address, as only the core can seal them.
- **Tunnels need more room** than programs' datagrams, as they carry programs' packets whole, headers and all. A
  program may send 60 KiB (61 KiB encoded), and the tunnel around it adds a few hundred bytes, so the stack's check
  refused (and the cell silently dropped) phones' biggest messages. Datagram sockets now take their own limits, and
  tunnels' allow 64 KiB less 512 bytes for their own packet and frame headers. Cells and the core log a datagram they
  still can't tunnel, rather than dropping it unseen.
- **Relays** (like LTE's relay nodes, or IAB) are cells whose backhaul is the cellular network itself: a computer which
  is both a phone of the network and a cell, so a tower needs no other link. Its phone gets an address and a default
  route as any phone does, and its cell reaches the core through them (`celld add 10.64.0.1`, the gateway's address, always
  works). Relays can chain.
  - The stack lets several handlers share a frame type (`on_frame` and `off_frame`), so the phone and the cell both hear
    `cell` frames. Each ignores the other's: the phone only takes frames from its own cell, and the cell only
    phones' requests.
  - A relay's cell reaches the core from its phone's address, which is how the core knows it's a relay. The core
    works out each cell's path, the relays its backhaul goes through, by following cells' addresses to the sessions
    of their phones. It tells cells their path whenever it changes (on attaches, handovers, and cells coming and
    going), and cells add it to their signed system information.
  - Loops: a relay's phone never uses a cell whose path includes its own computer, which would be behind it. The core
    refuses such attaches and handovers too.
  - Each relay wraps a phone's packet in another tunnel, and its phone's radio frame: 249 bytes more each, measured
    with the biggest message a program may send. The outermost tunnel, from the first cell to the core, has room for
    13 relays' worth, so a chain may have at most 10 relays (`MAX_PATH`), leaving some to spare. A relay's phone
    doesn't use a cell already 10 relays from the core, the core refuses such attaches and handovers for relays, and
    a cell the core says is further away stops broadcasting. The cost which will limit chains in practice is airtime,
    once it's modelled: every relay sends each packet over the low band again.
  - A relay only broadcasts while its phone has service (when its route to the core goes through the phone). Without
    it, the relay goes quiet, so its phones (and relays behind it) find another cell rather than sending packets
    nowhere.
  - Handovers through a relay are slower to set up, as the core's word reaches the relay through its phone, often
    after the phone handed over has arrived. A cell keeps a handed-over phone's confirmation for up to five seconds
    until the core's word comes.
- **Handover goes through the core** (like LTE's S1 handover) rather than between cells, so cells needn't reach each
  other. Packets on their way to the old cell during a handover are lost, not forwarded; the connection layer resends
  them. A phone reports a stronger cell after it has been 3 dB stronger for two seconds, measured every second.
- **What phones hear:** system information isn't encrypted, so every phone hears each cell's network name, ID, area
  and load, whatever its network. Phones remember the last 32 cells they've heard (of any network) for 30 seconds,
  noting for their own network's whether the system information checked out, so a cell claiming the name without the
  operator's certificate shows as a fake. They also remember their last 20 events (activated, attached, moved, lost,
  rejected). `cell monitor` shows all of this on one screen, sized for a pocket computer, with each cell's band, and
  works before activation too (`net.cell.listen`, or `cell on`, which keeps it listening).
- **Messages** travel on the control path: sealed between the phone and its cell, then over the cell's control
  connection to the core. Both halves of the journey are acknowledged, as radio frames get lost:
  - A phone numbers each message, and sends it every 5 seconds until the core says it has it (or won't take it, and
    why), giving up after a minute of tries. The core remembers the last 64 numbers from each phone, so a message which
    comes twice is only kept once. Up to 20 messages may be on their way from a phone. Without service (or while cell
    service is off), a message waits, and is sent once the phone has service: only tries while it has service count.
    Messages waiting are kept with the phone's others, so a phone which restarts sends them again, with the numbers
    they had: the core knows any it took already (unless the core restarted since).
  - The core keeps messages until the phone they're for is attached and acknowledges them, trying again every 10
    seconds. It refuses messages for numbers nobody has, keeps at most 50 for a number and 1,000 in all, and forgets
    them after a week. Phones remember the last 128 messages they've had, to drop repeats. The core numbers messages
    from a random place each time it starts, so a new message is never taken for an old one.
  - They're only kept in memory, so restarting the core loses undelivered ones.
- **Two networks with the same name.** A name only labels a network: phones go by its operator's keys. Once activated,
  a phone only believes cells certified by its own operator (or a partner), so another network's cells which give the
  same name show as fakes, and it never uses them. Activating is different, as the phone has no keys yet, and only the
  network which made the code knows it: the other network's core doesn't answer at all. So the phone tries the
  strongest cell of each operator with that name (as the cells' certificates say: they can't be checked yet), then the
  others, as a cell may not hear the phone. It moves on from a cell which hasn't answered within 5 seconds. Once a
  network's core has answered, its other cells are left out: they would say the same, and each wrong code counts
  against the code. At most 8 cells are tried.
- **Keeping in touch:** a cell which restarts, or whose core does, forgets its phones, though it may be broadcasting
  again before they notice. So a phone which has heard nothing from its cell for 5 seconds asks whether it's still
  known (a sealed `ping`, answered with a sealed `pong`). After four unanswered, it attaches again, keeping its
  address. A cell which gets a sealed frame from a phone it doesn't know says so (`unknown`, at most once a second), and
  the phone then asks every second, and attaches again after three unanswered. Anyone can send `unknown`, so it only
  ever makes the phone ask.
- **Losing the cell for a while**, behind a hill, say, or when the cell is suddenly out of reach. A phone whose cell
  has gone quiet stays attached: the status bar keeps the network's name, with no bars (`net.cell.info().fading`;
  `cell monitor` shows no bars too). Then:
  - **Resuming.** If it hears another of its own network's cells, well enough that the cell hears it too (8 dB above
    what's too weak to use), it asks that cell to take it (`resume`). The request is sealed with the key the phone
    would share with that cell after a handover (worked out from the attach's secret and the cell's ID), with a counter
    from the clock. The cell passes it to the core, which works out the same key, checks the request, and checks that
    its counter is newer than the last resume's, so a recording is no use. It then hands the phone to the cell as for a
    handover, without asking the old cell: the new cell `accept`s the phone, as after an attach, and the phone keeps its
    address and connections (`handover` in its events). This only works within the phone's own network, as a visited
    core doesn't know the key. A cell which only carries messages is only tried from another such cell. Each cell is
    tried once while the phone's cell is quiet, with 3 seconds to answer. A refusal (the core no longer knows the
    phone) makes the phone attach again. Anyone can send a refusal, though, so it only counts if no real answer
    follows within a second.
  - **Waiting.** Otherwise the phone waits for its cell to come back. It waits three intervals (but never less than
    four seconds) if there's another cell it may attach to, a partner's say, and 20 seconds if there's none. Only then
    does it count the cell as lost, and search and attach again, keeping its address. The status bar then says so.
  - **Holding packets.** Meanwhile the phone holds the packets it sends, up to 32, and sends those under 10 seconds
    old once it has service again: its cell is back, or it resumed, or it attached again. The core keeps the last 32
    packets it sent each phone (up to 64 KiB), for 10 seconds. Back in service, the phone tells its cell when the
    last thing it had from it was sealed (`resync`, from the counter, which goes by the clock), before it sends what
    it held. The cell asks the core (`replay`) to send again whatever it sent after that (allowing 50 milliseconds for
    the clocks being apart) and before the phone asked (when it sealed `resync`). What came later reached the phone,
    such as the answers to what it held, which would otherwise come twice. The core does this at most once a second,
    and only for a cell the phone uses. It keeps what it sends again, in case the phone loses its cell again first.
    With version 9 (below), a packet which comes twice is only taken once.
  - **Connections** are told the way is back. Each one sends its first unacknowledged message at once, and starts its
    tries afresh. It waits as long as a round trip takes again, not the half a minute its timer may have grown to
    (it doubles at each try).
- **On the move** (version 9 of the protocols), a cell may be gone in a moment, and waiting seconds to be sure costs
  more than asking. A phone knows it's moving from how far away its cells are (which the modem says with each frame):
  one is 2 blocks nearer or further than it was, in the last 10 seconds. A phone which stands still does all of the above
  as it says there, and sends nothing more than it did. On the move:
  - **Checking its own cell.** Every quarter of a second it looks at its cells, going by the last thing it heard from
    each rather than an average. When it has heard nothing from its own for half a second, it asks whether it's there (a
    `ping`, which says when it was sent, and the `pong` says so back). Without an answer in twice the time answers take
    (from a quarter of a second up to two, so a busy or distant network isn't taken for one which is gone), the cell is
    gone, and the phone resumes through another: first one it has heard since, as what hid its own may hide others, then
    any. It gives that one 0.4 seconds (or twice the time the last one took), then asks the next. An answer which comes
    later still counts, unless one asked after it took the phone already, as the core goes by the last. A cell which
    didn't answer is asked again once it's heard again. So a phone is on another cell about a second after its own is gone,
    or a moment after it hears one.
  - **Numbers.** Each packet between a phone and its core has a number (`n`, beside the packet), which counts up from
    the clock, and each end remembers the last 256 it had. So a packet can be sent again without being taken twice: once
    it has service again, the phone sends again what it sent since it last heard its cell.
  - **Two links.** A phone uses a second cell as well as its own, at another computer if it can, as what hides one of a
    site's cells mostly hides the others. Each packet goes through both, each way, and the numbers tell which came already:
    losing one cell costs nothing. It asks for the second as it resumes, naming the cell it keeps (`resume` with `keep`),
    and the core gives the new cell the phone without taking it from the other. From then on, whatever the phone sends says
    which its other cell is (`also`), since when (`links_at`, by its clock), and which it counts as its own (`first`).
    Each cell tells the core when that changes (`links`), and the core has any other cell forget the phone. Until the phone
    has said so, the new cell may not have reached it, so the core keeps the others, and takes the phone from the new one
    after 3 seconds. The better of the two is the phone's own: moving from one to the other only takes telling the core.
    A second which is gone is kept for 20 seconds, as it's often back in a moment, but makes way for any other.
  - It takes twice the packets on the air, and for a phone which keeps moving, a path to trace for each of the two. So it
    can be turned off: "Two links" under Advanced settings, `cell twolinks off` or `net.cell.setTwoLinks(false)`. It's
    only used on the phone's own network, as a visited core doesn't know the key a cell is asked with; with a core and
    cells of this version; between cells which carry packets; and not by a relay, as the relays' paths above need its
    way to the core to be one. Otherwise, and with older cells, a moving phone uses one cell, and is handed over as above,
    after half a second instead of two. `cell status` and `cell monitor` (`+`) show the second cell.
- **Handover's last step** is the phone telling its new cell it has arrived. It repeats that every second until the
  cell acknowledges it, and attaches again after five tries.
- **What can't be checked can't interrupt.** Until a phone and its cell share a key, a frame which says it's from the
  cell may be from anyone in range. A refusal only counts if no real answer follows within a second. A handshake
  message is read with a copy of the handshake (`Handshake:clone`), as one which doesn't read would spoil it. The
  core keeps up to four attaches and activations under way for each phone at each cell, so a request which only says
  it's from a phone doesn't replace the phone's own, and at most 64 activations in all, for 30 seconds each.
- **Addresses** are kept for the core's lifetime: a phone which attaches again gets the same one. Restarting the core
  gives phones new addresses, which ends their connections.
- **DNS.** The core may give phones up to four DNS servers and a domain (`cellcore dns 10.64.0.1`,
  `cellcore domain acme`), in the attach reply, sealed to the phone with the rest of it. A change reaches phones
  attached now through their cells, as a sealed control message (as an SMS does), and visitors through their host's
  core; a phone which is roaming at a host which doesn't pass it on hears of it when it next attaches. The phone checks
  what it's given as the core does, and uses it after `net.dns` and DHCP's servers, and only while it's attached at a
  cell which carries packets (not at an SMS-only one).
- **Phones' names.** With `cellcore hostnames 10.0.0.53`, the core registers each attached phone at that DNS server
  (`dnsd`, which must allow it), as its subscriber's ID (`acme-0042`), in the zone given or else the domain, for an
  hour, and again every half hour while the core runs. The name isn't the computer's own hostname, which anyone could
  set to another's. A subscriber who's removed (or whose phone is detached) loses the name. Updates are signed with
  `cellcore hostnames key`, if the server asks for one. The core's service does this, with `dns.updater`.
- **The core and cells run in the background process,** as the phone does, so the computer stays free, and they start
  with it. `cellcore setup` (or `cellcore start`) and `celld add <core>` (or `celld start`) start them and remember
  to; `cellcore stop` and `celld stop` stop them. A cell keeps its cores and settings (`/.cell/cell`), and `celld`
  changes one at a time (`celld add`, `remove`, `set` and `unset`, through `net.cell.configureCell`), checking it
  first, so a mistake changes nothing. Most changes are made while it runs, without its phones noticing: a core added
  or removed (the other networks carry on), and where it says it is, its name, service, interval and power. Its area, and a
  band other than the one it's on, are said to each core as it connects, so for those it starts again. It won't go to
  a band none of its networks has a carrier in. `net.run` passes every event to each service after the stack has handled it, and services
  never see `terminate`. A service is a set of coroutines (`cc.internal.net.tasks`) which use connections as programs
  do; anything the stack itself sends them is queued, with a `net_cell` event (at most one queued) to wake them.
- **Managing the core** happens while it runs, over the same port: a connection's hello says whether it's a cell or an
  administrator. The core's own computer is always allowed, so `cellcore` on it is just a client over the loopback
  address, and `cellcore remote <core>` works the same from anywhere, even a phone through the core's gateway address.
  - **Requests** are `status`, `allow`, `deny`, `add`, `remove`, `set` (bar a subscriber, or keep them from roaming),
    `log` (the last 100 lines, kept in memory), `carry` and `uncarry` (roaming), and `stop` and `restart`. Only
    `setup` and `start` need the core's own computer: a core which isn't running has nothing to connect to.
  - **Stopping and restarting** from afar: the core answers, closes that connection, and a second later stops, or
    starts afresh as if its computer had restarted. Cells connect again by themselves, and phones find out they've
    been forgotten and attach again.
  - **Programs** manage a core with `net.cell.manage(core)`, which gives an object with a method for each request.
    `cellcore` is built on it. A computer the core doesn't know yet can wait to be allowed, as `cellcore remote` does.
- **Allowing computers:** a computer the core doesn't know yet waits, with its connection open, and the core lists it
  with its claimed ID and its key's fingerprint. `cellcore allow <ID>` shows the fingerprint and asks whether it
  matches the one the computer shows, then saves the full key (never the ID alone) with its role in `/.cell/cells`.
  The waiting computer carries on at once. At most 16 wait at a time, each for up to ten minutes. `cellcore deny`
  refuses a key from then on and drops its connections.
- **Files:** subscribers are in `/.cell/subscribers` and codes in `/.cell/codes`, both on the core, and only the
  running core changes them.
- **Forwarding:** `cellcore` turns `net.forwarding` on and saves it, as phones' packets go through the core.
- **Floods:** each attach request costs the core three X25519 operations, and nothing limits how often a cell relays
  them. As NETWORK_STACK.md §9 says, floods can only be limited; a per-cell limit would be the next step.
- **Roaming** is built much as designed above. The network a phone belongs to is its *home*; one whose cells it
  uses instead is *visited*.
  - **One big cell.** To the home core, the visited core is a cell: over the connection between the two cores (see
    **Agreements**), it gets a key for a tunnel, as cells do. A roaming phone's
    attach handshake goes phone → visited cell → visited core → home core and back. Only the home core can answer it
    (it's `Noise_IK` with the home operator's key), so the visited network can't attach a phone by itself, or read
    what the two say. The home core gives the phone its usual address.
  - **Keys.** A phone's key with a cell is still an HMAC of the handshake's secret and that cell's ID. The visited
    core tells the home core which of its cells the phone is at, the home core makes the key, and the visited core
    passes it to the cell. For a handover between two visited cells the visited core asks the home core for the new
    cell's key, and does the rest itself.
  - **Packets** go phone → visited cell → visited core → home gateway, and back the same way: the visited core has a
    tunnel ID of its own for each visitor, and swaps it for the home core's. The tunnel between the cores is sealed
    like a cell's, and arrives at the visited core on port 2154. It counts as one relay towards the limit on how
    deeply tunnels nest. A roaming phone's connections stay open, as its address is its home network's. A core may
    send down the tunnel from another address than the one the other core reached it at (it sends from the one it has
    towards the other), so each core, if a tunnel's packet comes from an address it doesn't know, tries the other
    networks' tunnel keys.
  - **Which cells to trust.** A phone can't check a visited cell's system information with its own operator's key. So
    the home core tells each phone, in the handshake's answer (which only that phone can read), the names of the
    networks it may use and the keys their cells are certified with. The phone remembers them (in `/.net/sim`), so it
    can roam straight after starting far from home. It hears of a new partner the next time it attaches.
  - **Choosing a network.** Left to itself, a phone uses its home network wherever it can hear it, and a partner's
    only where it can't. It stays on its home network until it loses it. While roaming, once its home network's best
    cell has been 3 dB stronger than the cell it's on for 5 seconds, it goes home. Between networks it attaches again
    rather than being handed over, which takes a moment, and its address stays the same. A phone which has just
    started, or been activated (which now tells it its partners), listens for three seconds before it uses a partner's
    cell: otherwise a partner's cell heard a moment before its own network's would keep it roaming at home.
    `net.cell.setNetwork` tells
    it to use one network only, and `net.cell.networks` lists those around. A phone may be told to use any network,
    even one it knows of no agreement with: it tries that network's cells at once (whether or not it turned the phone
    away lately), keeps trying while it's turned away, and learns the network is a partner if it is.
  - **Cells which don't hear the phone.** A phone may hear a cell well enough to choose it, while the cell doesn't hear
    the phone: at the edge of the cell's coverage, the phone's radio being the weaker. Preferring its home network
    whatever the signal, such a phone used to try its home cell again and again, and stay without service beside a
    partner's strong cell. Now, when an attach through a cell gets no answer at all (a refusal doesn't count), the
    phone leaves that cell alone for 30 seconds, then twice as long each time it happens again, up to five minutes,
    and attaches through the next best cell, a partner's if need be. It only tries such a cell sooner when there's
    nothing else, doesn't go home to one, and asks to be handed over to one only when no other cell will do. An
    attach which works forgets the cell's failures.
  - **Networks it doesn't know.** A phone only hears of new agreements when it attaches, so one which made its way
    out of its home network's coverage before an agreement was made wouldn't know it may roam. Where it can hear
    neither its home network nor a partner's, a phone left to choose tries other networks' cells too, strongest
    first, as real phones do. The visited core passes the attach on if it carries the phone's network, and the home
    core's answer brings the new partner list, so the phone can check that network's cells from then on. Until then
    it uses what it heard of the cell, which is safe, as the handshake is with its own operator. A network which turns
    it away (or doesn't answer) is left alone for a minute, like a real phone's forbidden networks.
  - **Agreements** are made by the two cores' administrators. Each core keeps one for each other network (in
    `/.cell/networks`): that network's core's key, ID and signing key, its number prefix, where its core is (if this
    one connects to it), and what the two do for each other: whether this network carries the other's phones
    (`cellcore network <network> carry on`), whether its own phones may use the other's cells (`roaming on`, or
    `home on`), and whether the two networks' phones exchange messages (`messages on`). One secure connection between
    the two cores (with the role `network`) carries all of it, whichever opened it: a core told where the other is
    (`cellcore network <network> core <address>`) connects, and keeps connecting. Each core's hello says what it does
    for the other, and each message after says what it's for (`s`). The first time, the other core's administrator
    allows it with `cellcore allow`, after it shows its fingerprint, the network it says it is and what it offers;
    allowing it makes the agreement there too, accepting the offer. A core is remembered as its network, and can't
    come back as another, and the core which connected keeps the other's key from the first time. If both cores
    connect at once, both keep the connection opened by the core with the smaller key. `cellcore deny` and
    `cellcore network <network> forget` end it from either side, and `cellcore networks` shows each agreement both
    ways. Carrying goes one way: for each network's phones to use the other's cells, each core carries the other's,
    over the same connection. Older versions had a connection for each direction and another for messages, kept in
    `/.cell/cells`, `/.cell/roaming` and `/.cell/peers`: a core with no `/.cell/networks` makes its agreements from
    those once, and leaves them as they were. Both cores need this version (version 3 of the cellular protocols).
  - **Partners as good as home** (LTE's equivalent networks). The home core's administrator may say its phones treat a
    partner as home (`cellcore network <network> home on`, kept in its agreement). Phones hear of
    it with the partner list (`home = true`), and remember it in `/.net/sim`. They use such a network's cells as
    readily as their own network's (the strongest of either), aren't roaming there (no `R`, and the bar shows their
    own network's name), stay on it until they lose it (as on their own network: moving between two networks means
    attaching again, so they don't), and may use it even if their subscription doesn't include roaming. This is for
    national roaming between two operators, each of which carries the other's phones and treats the other as home.
  - **Full MVNOs:** a network with a core but no cells, whose phones only ever use partners' cells, which it treats as
    home. Its phones can't activate through its own cells, as it has none, so activation goes through partners too:
    a phone which hears no cell of the network it's activating on tries the strongest cell of each network around.
    That network's core passes the activation on to the phone's own core if it carries its phones (as it does
    attaches), and turns it away otherwise, and the phone tries the next. The activation's answer brings the partner
    list, so the phone can check its partners' cells at once.
  - **What a visited network can do** is carry a phone, or not. It can't speak for phones which aren't with it: the
    home core only takes messages, handovers and packets for a phone from the cell (or visited core) it's at. A
    subscriber whose entry has `roaming = false` is refused when roaming.
  - **Messages** to and from a roaming phone go through the visited core to the home core, which keeps them as ever.
- **Subscribers with a network of their own.** A subscriber is a phone, with one address, unless the core is told
  otherwise (`cellcore set <id> range|subnet <network>|none`, or Type in its menu):
  - **A router, with a range**: part of the core's own addresses (`10.64.5.0/28` of `10.64.0.0/16`, say), for a small
    remote site which needs none of its own. The rest of the network already sends the core's addresses to the core,
    so nothing else changes. No phone is given an address in a range, and those which had one get another.
  - **A site, with a subnet**: a network which isn't the core's (`192.168.5.0/24`), for a site with addresses of its
    own, bridged to the rest through the core, or given a second way in. Other routers need a route to it through
    the core: the core's RIP tells them, as it does its fixed routes.
  - **Either way** the phone has an address like any other, and while it's attached the core routes the network to
    that address (a route on its gateway interface, more specific than its own network's), wherever the phone is,
    roaming included. The phone may then send from addresses in its network as well as its own; anything else from
    it is still dropped. It's told what it has as it attaches (in the core's sealed answer, so through any cell), and
    `cell status` shows it: using it is its user's business (an interface with an address in it, and forwarding on). A range
    mustn't have the gateway's address in it, a subnet mustn't overlap the core's addresses, and no two subscribers'
    networks overlap. Changing a subscriber's kind cuts their phone off, so it attaches again as what it now is.
- **Renaming a network** (`cellcore rename ZETA`, or Name under Network settings in the menu). The core writes the new
  name, keeps the one it had with the last four (`former` in its settings), and starts afresh, as `cellcore restart`
  does. A network's name is in its cells' certificates, in their system information, in every phone's SIM, in the
  attach handshake and in other networks' agreements: each follows by a key it already trusts, so nothing need be
  set up again.
  - **Cells** join again by themselves, and are certified under the new name.
  - **Phones** know their operator by its signing key, which is on every cell's certificate. A cell named for a
    network the phone doesn't know, certified with a key it does (its own operator's, or a partner's), is that
    network under a new name, if its certificate is newer than any the phone has seen under the old one (a
    certificate issued later expires later; what the phone had seen is kept with the SIM). Then the phone takes the
    name, and attaches by it. A cell which still names the old network, with an older certificate, isn't used.
  - **Phones which were away** when it happened, roaming where they hear none of their own network's cells (or
    with a network which has none), attach by the old name. The core answers attaches by any of the names it had, and
    says what the network is called in its answer, which only it could have written: the phone takes that.
  - **Other networks' cores** know a core by its key. One which says it's another network's than the agreement says
    (as it connects, or as it's connected to) is the same core, renamed: the agreement, and messages waiting for its
    phones, are kept under the new name, unless another agreement has that name. Its hello says what it was called,
    so that a network which carries its phones takes attaches by the old names too.
  - `cellcore setup`, run again with another name, keeps the old one the same way.
- **Menus.** `celld` and `cellcore`, run with nothing asked of them, open a menu (`celld status` and `cellcore
  status` say what they used to): how the cell or the network is doing, kept up to date, and everything the commands
  can change, to look through and change where it's shown. A cell's has its status, cores and settings; a core's its
  status, the computers waiting and allowed, cells, subscribers, agreements with other networks, carriers and the
  like, and its log, and offers to set a core up where there's none (`cellcore remote <core>` opens another
  computer's). They ask `net.cell` and the core for exactly what the commands do, so what's refused is said and
  changes nothing, and they ask before anything which costs phones their service. The phone's menus (`cell gui`) and
  these are made of the same lists, questions and lines to type in (`cc.internal.net.cell.menu`); while a menu waits
  for a core's answer, what's typed is kept for afterwards.
  - **Carriers are ticked, not typed** (`cc.internal.net.cell.carrier_menu`): the bands, and in each its carriers with
    their frequencies. A core's lists every band, with how many cells are on each carrier, and each tick is the
    network's at once. A cell's lists what its cores offer, each carrier with the networks which have it (one it's
    set to which is no longer offered is there to untick), a band as a whole for whichever carrier its core picks,
    and the override; what was ticked is the cell's when the screen is left, after asking if that may restart it.
  - **Drawing.** A screen is only drawn when what's on it changed, and a list writes only the lines which differ
    from what's there. Over a remote shell every event of the computer reaches the menu, drawing included: a screen
    which drew itself for each made more of them than it could keep up with, and keys arrived late.
- **Shared cells** (like LTE's multi-operator core networks): one cell may serve several networks, whose operators
  plan a site together where neither would build alone. `celld add core.acme` and `celld add core.beta` connect the
  cell to each core,
  each of which allows and certifies it as one of its own cells, and gives it a tunnel key.
  - **System information** names each network the cell serves (up to eight), each with its own part: the certificate
    that network's operator gave the cell, the cell's path to that core (relays are per network), and a signature
    over it with the cell's one key. A cell of one network sends the same, with one part. A phone checks each part it
    has a key for, and remembers each cell once, with the networks it serves, so its signal is measured once.
  - **Choosing:** a phone picks a cell and a network together: the best network (its own or one it treats as home,
    then a partner, then, as before, one it doesn't know), then the strongest cell. Its attach says which network it
    chose (`via`), and the cell sends it to that network's core, naming the phone's own network if that's another, so
    roaming through a shared cell works as through any other. The cell keeps each phone's context with its network,
    and carries its packets through that network's tunnel (each tunnel has its own key, which says whose a datagram
    is, so one port takes them all).
  - **Handover** stays within the network a phone is on, to any cell which serves it, shared or not. A roaming phone
    whose cell also serves its own network goes home through that same cell after five seconds, though it's no
    stronger there.
  - **Losing a core:** the cell stops naming that network, and its phones move on, while it serves the others. The cell
    connects to each core on its own, and is serving while it serves any network. `celld` shows each core's state, and
    a second core of a network it already serves is refused.
- **Messages between networks** are apart from roaming: two networks may exchange messages without carrying each
  other's phones, and the other way round.
  - **Number prefixes.** Each network may have a number prefix, 1 to 8 digits, given at setup (`cellcore setup ACME
    10.64.0.0/16 555`) or later, without a restart (`cellcore numbers 555`). It's kept in `/.cell/config`. Numbers
    stay as they were within a network; another network's phone is written with its network's prefix in front of its
    number there (`6660042`). A network's own numbers may be written that way too. A subscriber's own number comes
    first; then the longest prefix which fits wins, so `55` and `555` can be different networks'. A number which is
    nobody's here and has no prefix the core knows gets "Destination not reachable" (a network with no prefix, which
    exchanges messages with nobody, still says nobody has it). A phone hears its network's prefix when it attaches,
    and shows its full number (`5550042`).
  - **Peers.** Two networks exchange messages when both agreements say so (`cellcore network <network> messages
    on`). Messages then go both ways over the connection between the cores, which is secure (NETWORK_STACK.md §9),
    so they're encrypted between the cores, though not end to end. Both networks need a prefix, and different ones.
    `cellcore peers` lists them, and `cellcore network <network> messages off` (or `cellcore deny`, from the other
    side) ends it. A new prefix goes over the connection, which stays, so phones roaming there keep their service.
    Each core keeps its peers' prefixes in their agreements, so after a restart it knows their numbers before they
    connect again.
  - **Delivery.** A phone's message for another network's number goes to its core, which passes it on with a number
    of its own, and the sender's full number. The other core keeps it for its subscriber as it would its own phones',
    and answers whether it has taken it, or why not ("Nobody has the number 6669"), which the sending phone hears.
    When the other core isn't connected, or doesn't answer within 20 seconds, the sending core keeps the message and
    tells the phone it has it, as for its own phones' messages. It sends it again when that core connects, and every
    30 seconds while it hasn't answered; the other core remembers the last 256 messages each peer sent, so one which
    comes twice is kept once. If the message is refused after all, or not taken within a week, or the agreement ends,
    the sender gets a message from its own network saying so ("Not delivered to 6669: Nobody has the number 6669").
    At most 1,000 messages wait for other networks. A core only takes messages from a peer's own numbers, so a network
    can't send in another's name. The recipient sees the sender's full number, so an answer finds its way back.
- **The phone's menus and status bar.** `cell gui` is the phone as its user sees it, drawn for a pocket computer's
  26 columns and usable on any computer, with the keyboard alone or the mouse, in greys where there are no colours.
  - **The status bar** is the screen's top line: the name of the network in use on the left (or what the phone is
    doing: "Searching...", "Connecting...", "No service" after ten seconds of searching), the signal as four bars in
    brackets on the right (`[||..]`) with indicators and a space before them: `SMS` on a cell which only carries
    messages, then `R` when roaming (`SMS R [||..]`), and between them a
    note such as "1 new msg", or, when there's nothing new, the time of day in the world (as a clock shows it, in
    grey, where there's room beside the name). The bar is dark grey, with colours or without. There's no bar while
    cell service is turned off or the phone has no SIM, and what runs beneath it gets the line back (as a
    `term_resize`). `cell bar [program]` runs any program beneath the bar (a shell, if none is given), in a window
    one line shorter. A computer with a SIM starts beneath it: the message of the day, the startup files and the
    shell run there (leaving that shell turns the computer off, as it would anyway), unless `cell bar off` turned
    it off (the setting `cell.bar`, which also hides a bar shown now; `cell bar on` shows it again). A program which is already beneath a bar
    doesn't get a second one.
  - **Menus:** messages, as a conversation with each number (the list has the newest first, and which have new
    messages or one which wasn't sent; a conversation has those from the number on the left and those sent to it on
    the right, with how each got on, above a line to write in, and opening it reads its messages; messages can be
    deleted, one or a conversation at a time, and one which wasn't sent sent again), writing to a new number, networks
    (every network in range and the SIM's own and partners', with signal, which is in use and which is chosen;
    choosing one keeps the phone to it, and "Automatic" lets it choose), cell service off and on, and the monitor.
    Every screen is left with Q or Backspace (the first quits), but for a conversation, where Q is a letter and
    Backspace in an empty line leaves; and a key held down never leaves two at once.
  - **Advanced settings** (in the menus, and `cell bands`, `cell pin`, `cell power`; `net.cell.setBands`,
    `net.cell.pinCell`, `net.cell.setPower`, which shows the device's limits as `net.cell.transmitPower` gives them): the
    bands the phone may use, and one cell to pin it to. A phone chooses its cell by itself, and nearly always should;
    these are for a phone which stays where it is and chooses badly, above all a relay's, whose phone is its cell's
    way to the core and should use a cell with a good link of its own rather than the strongest. On bands it may not
    use, it doesn't listen either (searching, or camped), so it's never offered their cells. Pinned to a cell, it
    attaches through no other and is never handed over: where it can't hear that cell, it has no service, though
    others are in reach. Both are kept (`/.net/phone`), and a change which rules out the cell it's on makes it look
    again at once. They say nothing about the cell a relay itself runs, which goes on the bands `celld` was told.
  - **The same from the shell:** `cell networks`, `cell network <name>|auto`, `cell on` and `cell off`.
  - **What it's built on.** The menus only use `net.cell`: `info` (which also has `enabled`, `signal`,
    `serving_network`, `roaming`, `selection` and `unread`), `messages`, `markRead`, `deleteMessage`, `send`,
    `networks`, `setNetwork` and `setEnabled`, so other programs can do all they do. They redraw on the events
    `cell_state`, `cell_message`, `cell_sent`, and `cell_messages`, which is queued when the kept messages change in
    another way (one was read or deleted), so a bar in one tab follows messages read in another.
  - Turning cell service off stops the phone altogether (it neither listens nor sends, and has no address) and is
    remembered across restarts in `/.net/phone`, as is the chosen network.
- **Not built yet:** idle mode and paging, cell broadcast, numbers in DNS, and the SIM PIN.

The phase's test, walking across the eight test cells with an open connection, needs the towers to reach a core. In
the virtual network, a phone walks past three cells with an open connection and keeps every message. A game test
activates a phone over the air, attaches, reaches the network, and sends itself a message, through one cell, with the
core and cell running in the background. Then the phone manages the core through the network, once the core has allowed
it.

Roaming is tested in the virtual network with two operators side by side (`cell_roaming_spec.lua`): a phone walks out
of one's coverage, across the other's two cells and back, with an open connection, and keeps every message. Others
cover going home (only once home is stronger), trying a network the phone hasn't heard is a partner, being told which
network to use (also one it knows of no agreement with, and one which turns it away), a home cell which hears too
faintly to answer (the phone roams, and tries home less and less often until the cell hears it), a partner treated as
home (no roaming there, staying on it, and letting subscribers who mayn't roam use it), a network with no cells of its
own whose phone activates through the partner which carries it (after another network turns it away), agreements
which are missing or ended, cells which only claim to be
a partner's, messages on a bad link, either core restarting, a visited core overstepping, and about 10,000 control
messages between the cores with a field made bad. `cell_service_spec.lua` has two cores make an agreement over a
connection, lose each other, and end it. A game test has three computers: two networks' cores and cells, and a phone
which activates at home, hears of the other network, is told to use it, reaches its home gateway and sends itself a
message through it, and is sent home again, where it stays when left to choose, though the other network's cell is
stronger. While it roams, the test runs `cell gui` on a pocket computer's screen, and checks the status bar's network,
`R` and "1 new msg", opens the message in the menus, and sees the note go.

Shared cells are tested in the virtual network (`cell_sharing_spec.lua`) with one cell serving two operators: each
network's phone attaches through it to its own core, gets its own network's address and reaches the server; a phone
is handed over between the shared cell and its network's own and back with a connection open; a phone roams on the
other network at the shared cell and goes home through it; and the cell stops naming a network whose core it loses,
whose phone moves on, while the other stays. `cell_service_spec.lua` has a cell keep two cores, lose one, and refuse a
second core of a network it serves.

Messages between networks are tested in the virtual network with two operators whose cores exchange messages
(`cell_messaging_spec.lua`): both ways, to a network's own numbers written in full, to numbers nobody has and
prefixes nobody has, kept until the other network's phone is on, kept while the other core can't be reached and sent
when it's back (and the sender told if it's refused then, or kept too long, or the agreement ends), a core which
doesn't answer, a message which comes twice, a peer speaking for numbers not its own, and messages between the cores
with something unexpected in them. `cell_service_spec.lua` has two cores agree
over a connection, take a second role (carrying phones too), change a prefix, and end it; checks prefixes which
are missing or the same are refused; and has a core know a peer's prefix again after a restart, before it connects.

The menus and the bar are tested against a made-up phone (`spec/programs/net/cell_gui_spec.lua`): what the bar shows
in each state and at each width, with and without colours; that it comes and goes with cell service and the SIM; and
each menu with keys and with clicks, on a pocket computer's screen and a wider one. A last group of tests uses the
menus at random (keys, typing, pasting, clicks on and off the screen, resizing, terminating) while the phone changes
at random (states, networks with long names, messages of a thousand characters or sixty empty lines), on screens from
80 by 30 down to 1 by 1: about 16,000 things in all, none of which may raise an error. That found one fault: the
monitor, opened from the menus, took a termination as leaving it, so the menus carried on.
