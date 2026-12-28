# Door panel: how it behaves

Button
- A change of the button only counts once the level has been steady for 20 ms.
- Short press (let go before 1.5 s): the door unlocks for 5 seconds, then locks. A new press while it is unlocked
  starts the 5 seconds again.
- Long press: once the button has been held for 1.5 s, hold-open switches on (or off, if it was on). One long press
  switches once, however long it lasts, and letting go afterwards does nothing.
- In hold-open the door stays unlocked and short presses do nothing. Switching hold-open off locks at once.

Light
- off while locked, on while unlocked, blinking (500 ms on, 500 ms off) in hold-open.

Serial port
- Lines end with `\n`; a `\r` before it is ignored.
- `OPEN` unlocks like a short press and answers `OK`.
- `STATUS` answers `LOCKED n`, `OPEN n` or `HOLD n`. n is how many short presses and OPEN commands have been
  accepted since power on.
- Anything else answers `ERR`.
- A line of more than 16 characters is ignored as a whole and answered with one `ERR`.
- The receive buffer holds about 30 bytes. What does not fit is dropped; what is already in it stays good.
- Answers end with `\n`.

The panel stays powered for months. The millisecond counter is 32 bit and starts again at 0 after 49.7 days.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
