# IMU Rehab — wearable-driven serious game for home stroke rehabilitation

A low-cost system that turns upper-limb rehabilitation exercises into a game a stroke survivor can play at home,
while a doctor follows their movement quality remotely.

The patient wears one motion sensor on the wrist like a watch. As they move their forearm, the sensor streams
motion over Wi-Fi to a server, which measures each repetition and steers a 3D gardening game: harder when
movement is good, easier when it struggles. A web portal lets doctors set plans, watch sessions live, and read
progress reports.

Built as a CSE 3200 project. It is the first, single-sensor prototype of a larger multi-IMU research design.

> **Research prototype, not a medical device.** Quality scores, thresholds and adaptation rules are
> unvalidated placeholders. Nothing here demonstrates clinical effectiveness, and one wrist sensor cannot
> detect trunk compensation.

## Why

Stroke rehabilitation needs many repetitions over months, but supervised therapy time is short and home
exercise is repetitive and unmonitored. This project explores whether a cheap wearable plus a game can keep
patients practising at home and give clinicians objective data on how they move, not just whether they did.

## System at a glance

```mermaid
flowchart LR
    subgraph Wearable["Wrist wearable"]
        IMU["ICM-42688-P<br/>accel + gyro"] -->|I2C| ESP["ESP32"]
        LC["HX711 load cell<br/>(optional)"] --> ESP
        ESP --> HAP["DRV2605L<br/>haptic motor"]
    end

    subgraph Server["FastAPI server"]
        ING["Ingest<br/>validate + log raw"] --> ORI["Orientation<br/>pitch / roll"]
        ING --> FEAT["Rep features"]
        FEAT --> QUAL["Quality score<br/>+ next level"]
        DB[("PostgreSQL")]
        RAW[("data/raw<br/>.jsonl")]
    end

    GAME["Godot game"]
    WEB["Web portal<br/>Next.js"]
    DOC(["Doctor"])
    PAT(["Patient"])

    ESP -->|"Wi-Fi WebSocket<br/>/ws/imu"| ING
    ING --> RAW
    ORI -->|"UDP 4242<br/>tilt"| GAME
    GAME -->|"POST /api/game_event<br/>rep finished"| FEAT
    QUAL -->|"quality, next_level"| GAME
    QUAL --> DB
    ING -->|"rep_done"| ESP
    DB --> WEB
    ORI -->|"/ws/watch live"| WEB
    PAT --- Wearable
    PAT --- GAME
    DOC --- WEB
```

## How it works

1. **Sense.** The ESP32 reads accelerometer + gyroscope at ~100 Hz and streams timestamped batches over a WebSocket.
   Raw data is always kept unmodified for research.
2. **Control.** The server fuses the signals into forearm tilt (roll = pronation/supination, pitch = raise/lower)
   and sends it to the game, where it moves the player's hand.
3. **Measure.** When the game finishes a repetition, the server cuts out that window of sensor data and computes
   range of motion, peak speed, smoothness (number of speed peaks) and duration.
4. **Score.** Each rep gets a 0–100 quality score compared against the patient's own earlier reps of the same task.
5. **Adapt.** After a level, mean quality decides the next one: move up, repeat, or step back. Higher levels also
   need more movement per cursor distance.
6. **Feedback.** The wristband buzzes on each finished rep; the game shows timers, encouragement and a plant that
   grows healthy or wilts with jerky movement.
7. **Review.** Doctors see live traces, replay past sessions, follow trends and download a plain-language Word report.

### One repetition, end to end

```mermaid
sequenceDiagram
    autonumber
    participant W as Wristband (ESP32)
    participant S as Server
    participant G as Game
    participant D as Doctor portal

    loop every ~0.1 s
        W->>S: batch of ~10 samples (accel, gyro, timestamp)
        S->>S: validate, append to raw log, update tilt
        S-->>G: pitch / roll (UDP)
        S-->>D: live trace (WebSocket)
    end
    Note over G: Patient moves forearm,<br/>cursor follows, task completed
    G->>S: POST /api/game_event {level, task, rep, duration_s}
    S->>S: slice sensor window, compute features, score quality
    S-->>W: rep_done
    Note over W: buzz 1 s
    S-->>G: quality, level_quality, next_level
    S->>S: store rep in database
    Note over G: last rep of level → report screen<br/>next / repeat / go back
```

### Signal processing pipeline

```mermaid
flowchart LR
    A["Raw batch<br/>accel g, gyro °/s,<br/>device µs"] --> B{"Valid?<br/>schema, ranges,<br/>seq, timestamps"}
    B -- no --> X["Reject<br/>error reply"]
    B -- yes --> C["Raw log<br/>never modified"]
    B -- yes --> D["Clock map<br/>device → server time"]
    D --> E["Complementary filter<br/>gyro + accel → pitch, roll"]
    E --> F["Game cursor"]
    D --> G["Rep window<br/>last duration_s"]
    G --> H["Features<br/>range, peak speed,<br/>speed peaks, duration"]
    H --> I["Quality 0-100<br/>timing + smoothness<br/>vs own earlier reps"]
```

### Adaptive difficulty

```mermaid
flowchart TD
    A["Level finished"] --> B{"Any scored reps?<br/>(rep 1 of a task is unscored)"}
    B -- no --> N["Next level"]
    B -- yes --> C["Mean quality of level"]
    C --> D{"≥ 90"}
    D -- yes --> N
    D -- no --> E{"< 60"}
    E -- yes --> DN["Go back one level<br/>(floor: level 1)"]
    E -- no --> R["Repeat level"]
    N --> G["Cursor gain from level<br/>1.25× at L1 → 0.8× at L9"]
    DN --> G
    R --> G
```

Thresholds (90 / 60) are placeholders, not clinical values. Adaptation can be switched off; quality is still recorded.

## Architecture layers

The project follows a five-layer design; this prototype implements each layer with one sensor.

```mermaid
flowchart TB
    L1["<b>1 · Wearable</b><br/>ICM-42688-P + ESP32, timestamps, device ID, Wi-Fi"]
    L2["<b>2 · Acquisition</b><br/>WebSocket ingest, packet validation, dropped-packet + reset detection, raw log"]
    L3["<b>3 · Processing</b><br/>clock alignment, complementary filter, feature extraction"]
    L4["<b>4 · Assessment</b><br/>movement attempts, per-rep quality score"]
    L5["<b>5 · Application</b><br/>Godot game, adaptive level, haptic feedback, doctor portal, reports"]
    L1 --> L2 --> L3 --> L4 --> L5
```

## Firmware design

Sampling never waits on Wi-Fi: the two ESP32 cores split the work.

```mermaid
flowchart LR
    subgraph Core1["Core 1 · loop()"]
        R["IMU data-ready"] --> S["Read sample<br/>+ esp_timer µs"] --> B["Group into batch"]
        BZ["Buzz haptic 1 s<br/>(I2C, non-blocking)"]
    end
    Q[["Queue<br/>up to 10 s of batches"]]
    subgraph Core0["Core 0 · txTask"]
        T["Pop batch"] --> WS["Send on WebSocket"]
        WS --> RX{"rep_done<br/>received?"}
    end
    B --> Q --> T
    RX -- "yes: set flag" --> BZ
    Q -. "overflow: drop newest,<br/>seq still advances" .-> X["Server counts<br/>dropped packets"]
```

## The game

A 3D gardening game in Godot 4, adapted from the UERG design by Chen, Huang & Wang (*Procedia Manufacturing* 3, 2015),
which originally used Kinect. Nine levels, one task each, grouped by Brunnstrom recovery stage:

| Levels | Group | Tasks |
| --- | --- | --- |
| 1–3 | Easy | Dial the soil, sow seeds, water the pot |
| 4–6 | Medium | Weeding, deinsectization, photosynthesis |
| 7–9 | Difficult | Block wind, block lightning, receive sunlight |

Fully playable without a mouse: menus respond to wrist tilt and auto-advance. Mouse/keyboard fallback for testing.

## The portal

| Role | Can |
| --- | --- |
| **Patient** | Play in the browser, see own progress, message their doctor (text, voice, video, files) |
| **Doctor** | Manage patients and exercise plans, watch a session live, replay sessions, mark assessments, read and download reports |
| **Admin** | Create users, register wearables and issue device keys |

### Data model

```mermaid
erDiagram
    USERS ||--o| PATIENTS : "is (patient role)"
    USERS ||--o{ PATIENTS : "treats (doctor)"
    PATIENTS ||--o| DEVICES : wears
    PATIENTS ||--o| PLANS : follows
    PATIENTS ||--o{ SESSIONS : plays
    DEVICES ||--o{ SESSIONS : records
    SESSIONS ||--o{ REPS : contains
    PATIENTS ||--o{ ASSESSMENTS : "assessed in"
    PATIENTS ||--o| ALERT_RULES : "monitored by"
    PATIENTS ||--o{ MESSAGES : "thread with doctor"
    USERS ||--o{ AUDIT_LOG : "actions"
```

Raw sensor streams stay in `data/raw/*.jsonl` files; the database holds users, sessions and per-rep results.

## Hardware

- ESP32 + ICM-42688-P 6-axis IMU (I2C)
- Optional HX711 load cell for grip-force levels and DRV2605L haptic motor for feedback
- Worn on the back of the wrist, chip up — it tracks forearm motion, not the wrist joint

Wiring: [docs/hardware/connection-diagram.svg](docs/hardware/connection-diagram.svg).

## Tech stack

| Part | Built with |
| --- | --- |
| Firmware | Arduino C++ on ESP32, WebSockets |
| Server | Python, FastAPI, SQLAlchemy, Alembic, PostgreSQL |
| Game | Godot 4.7 (GDScript), desktop or web export |
| Portal | Next.js, React, TypeScript, ECharts / Recharts |
| Deploy | Docker Compose, Caddy (single origin, automatic HTTPS) |

### Deployment

```mermaid
flowchart LR
    ESP["ESP32"] -->|"ws / wss"| CADDY
    BR["Browser<br/>patient / doctor / admin"] -->|"http / https"| CADDY
    subgraph Docker["docker compose"]
        CADDY["Caddy<br/>:80 / :443"]
        API["api<br/>FastAPI :8000"]
        WEB["web<br/>Next.js :3000"]
        DB[("db<br/>Postgres 16")]
        CADDY -->|"/api /ws /play /lab"| API
        CADDY -->|"everything else"| WEB
        WEB --> API
        API --> DB
    end
    API --> VOL[("./data<br/>raw, processed, uploads")]
```

One origin for everything, so the login cookie reaches the site, API, browser game and WebSockets alike.

## Repository

| Path | Contents |
| --- | --- |
| [ESP_32/](ESP_32/) | Streaming firmware and hardware bring-up sketches |
| [server/](server/) | Backend: ingest, signal processing, scoring, API — see [server/README.md](server/README.md) |
| [imu-rehab-game/](imu-rehab-game/) | Godot game — see [imu-rehab-game/README.md](imu-rehab-game/README.md) |
| [web/](web/) | Web portal |
| [docs/](docs/) | Hardware diagram, end-to-end test report |
| [AGENTS.md](AGENTS.md) | Project scope, architecture and roadmap |

Setup and run instructions live in the component READMEs above and in [docker-compose.yml](docker-compose.yml) / [Makefile](Makefile).

## Status

**Working end to end:** sensor → Wi-Fi → server → game → per-rep score → adaptive level → doctor portal.

**Not yet:** experimentally validated quality formula and thresholds, cross-session baselines, multiple IMUs
(forearm, upper arm, trunk) for compensation detection, machine-learning assessment, clinical trials.
