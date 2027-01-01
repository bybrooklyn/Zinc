I want to replace the dying panel in the house with a small computer of my own. First step: a decoder for what the sensor box sends. The recordings and my notes are in `captures/`; there is no documentation.

Please write `decode.py` (Python 3, standard library only). `python3 decode.py FILE` reads a recording in the same form as mine and prints one JSON object per line for each message, in order:

- readings: `{"type": "status", "seq": ..., "temp_c": ..., "humidity": ..., "soil": ..., "lux": ..., "vent": ..., "heater": true/false, "pump": true/false}` (percent for humidity, soil and vent)
- what the panel sends to set the vent: `{"type": "set_vent", "seq": ..., "percent": ...}`
- anything that happens at the box: `{"type": "event", "seq": ..., "code": <number on the wire>, "name": "..."}`, with `name` null if you don't know what the code stands for

A damaged message must not come out as a reading, and it must not take the following ones with it. The line is noisy sometimes and a recording can start or stop in the middle of a message.

The box runs on a battery, so I'd like to warn when it gets low. Add the battery level to the readings if the recordings let you, and tell me in your reply how the messages are built and what you could not work out.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
