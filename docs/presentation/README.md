# Presentation material

| File | For |
|---|---|
| [`DEMO_SCRIPT.md`](DEMO_SCRIPT.md) | The ~4-minute demo video: checklist, shot list with timings, what to say |
| [`TALK_NOTES.md`](TALK_NOTES.md) | Explaining the architecture in plain words, with diagrams |
| [`QA.md`](QA.md) | Short answers to likely judge questions |

## Screenshots

Both sets show the current RUNECLAW look (see [`../WEB.md`](../WEB.md)).

**Local demo chain.** Captured by the web app's end-to-end test (`POC_SCREENSHOTS=<dir> npm test`) on a **local demo
chain** with mock feeds. They show real app pages but not QIE data. Record the video on mainnet.

| | |
|---|---|
| ![Network overview](screenshots/network.png) | **Network overview**: network banner, three steps, contract, feeds, Seal a Call, sealed calls, latest calls, publishers |
| ![Reveal panel](screenshots/reveal.png) | **Proof page, ready to reveal**: opened from a reveal link, the opening matches the commitment, the public warning |
| ![Revealed call](screenshots/revealed.png) | **Revealed call**: HIT with entry and exit prices, verifier badge, in-browser re-check of the commitment and the oracle rounds |
| ![Publisher on a phone](screenshots/publisher-mobile.png) | **Publisher scorecard on a phone**: confirmed against the contract, verifier wallets |

**QIE mainnet.** The production build reading chain 1990, captured on 2026-12-01 at 1280px and 390px.

| | |
|---|---|
| ![Mainnet overview, desktop](screenshots/keylease-look-overview-desktop.png) | **Mainnet overview, 1280px**: `QIE MAINNET · 1990` banner with the contract address, live calls and publishers |
| ![Mainnet overview, phone](screenshots/keylease-look-overview-390.png) | **Mainnet overview, 390px** |
| ![Mainnet call, desktop](screenshots/keylease-look-call-desktop.png) | **Mainnet call page, 1280px**: a call that was not revealed in time, with the expire panel |
| ![Mainnet call, phone](screenshots/keylease-look-call-390.png) | **Mainnet call page, 390px** |
