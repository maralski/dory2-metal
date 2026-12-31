# Mesa Sprint

An arcade racing game through a desert at dusk, in plain JavaScript, in two files.

racer.html is a page with the title Mesa Sprint and the style body { margin: 0 }, a canvas with the id game, 640 wide and 480 high, and a script tag for racer.js.

racer.js has five parts, in this order:

1. The canvas, found by its id, and its 2D context.
2. The variables, declared with let outside of all functions, because move and draw share them.
3. Two lines for the keys: addEventListener('keydown', event => { keys[event.key] = true; }); and the same with 'keyup' and false.
4. The functions drawCar, drawCactus, move and draw.
5. The last line, which starts the race: setInterval(() => { move(); draw(); }, 1000 / 60);

## The variables

- time = 60, the seconds that are left
- speed = 0, distance = 0, curve = 0 and score = 0
- x = 320, the middle of the player's car
- keys = {}
- rivals, a list of three cars with p = 0.05, 0.2 and 0.5, lane = 0, -0.3 and 0.3, and color = '#e03030', '#9040e0' and '#20b040'
- cacti, a list of eight with p = 0.05, 0.075, 0.11, 0.17, 0.25, 0.38, 0.57 and 0.85, and side = -1, 1, -1, 1, -1, 1, -1 and 1

p tells how near a car or a cactus is: 0 is at the horizon, 1 is at the bottom of the picture.

## move() changes the variables

1. When time is 0 or less, the race is over: return at once, so that nothing moves any more. Otherwise, time -= 1 / 60.
2. If ArrowUp is held, speed += 2, else if ArrowDown is held, speed -= 4, else speed -= 1. After that, speed is limited to 0 to 200.
3. distance += speed / 50, and then curve = 300 * sin(distance / 400).
4. If ArrowLeft is held, x -= 7. If ArrowRight is held, x += 7. The bend pushes the car outwards: x -= curve * speed / 20000.
5. When x is more than 250 away from 320, the car is on the sand, and speed is at most 60.
6. Every rival comes nearer: p += p * speed / 10000. When p is over 1.1, it is overtaken: score += 100, p = 0.05, and lane is a random one of -0.3, 0 and 0.3.
7. A rival is at rivalX = 320 + curve * (1 - p) ** 2 + lane * (40 + 500 * p). When its p is between 0.85 and 1 and rivalX is less than 90 away from x, the cars touch, and speed is at most 60.
8. Every cactus comes nearer: p += p * speed / 10000. When p is over 1.3, p = 0.05.

## draw() paints the whole picture, in this order

1. The sky: 8 bands, each 640 wide and 30 high, from top to bottom in #2b1055, #4b1d6b, #6e2a7b, #953a7f, #bb4c78, #dc6469, #f28157 and #ffa24a.
2. Forty stars in #ffe9c9, i = 0 to 39, 2 wide and 2 high: at x = (i * 137) % 640 and y = 34 + (i * 53) % 100.
3. The sun: a circle in #ffd84a with radius 70 around (sunX, 230), where sunX = 320 - curve / 4. Four bars cut through it, each from sunX - 72 and 144 wide: at y = 186, 3 high, in #f28157, at y = 197, 4 high, in #f28157, at y = 212, 5 high, in #ffa24a, and at y = 226, 6 high, in #ffa24a.
4. Seven mesas, i = 0 to 6, with a = 150 * i - 150 - curve / 2 and h = [40, 60, 35, 55, 30, 50, 45][i]: in #5a1a2b, beginPath, moveTo (a, 240), lineTo (a + 20, 240 - h), (a + 100, 240 - h) and (a + 120, 240), then fill. On top of each one a strip in #8c3a45, from a + 20 and 240 - h, 80 wide and 4 high.
5. The ground: for every y from 240 to 479, p = (y - 240) / 240, width = 40 + 500 * p, middle = 320 + curve * (1 - p) ** 2 and stripe = sin(20 * (1 - p) ** 3 + distance / 10) > 0. Each y gets four lines, 1 high:
   - sand from 0 to 640, #e2b36b if stripe, otherwise #cf9c55
   - curb from middle - width / 2 - 20 * p to middle + width / 2 + 20 * p, #ffd84a if stripe, otherwise #222222
   - road from middle - width / 2 to middle + width / 2 in #5c5c64
   - only if stripe, a white line from middle - 5 * p to middle + 5 * p
6. The cacti, the smallest p first: drawCactus(320 + curve * (1 - p) ** 2 + side * (50 + 400 * p), 240 + 240 * p, 130 * p).
7. The rivals, the smallest p first: drawCar(rivalX, 240 + 240 * p, 110 * p, color).
8. The player: drawCar(x, 460, 110, '#40e0d0').
9. Three texts in white 20px monospace at y = 26: 'SPEED ' + Math.floor(speed) at x = 20, 'TIME ' + Math.ceil(time) at x = 260 and 'SCORE ' + score at x = 460.
10. When time is 0 or less, the word FINISH in white 60px monospace at x = 212 and y = 220.

## drawCar(x, y, w, color)

A racing car from behind, made of rectangles in this order. Set the color of each part right before its rectangle:

| part | color | left | top | width | height |
|---|---|---|---|---|---|
| shadow | #3c3c43 | x - 0.54 * w | y - 0.05 * w | 1.08 * w | 0.08 * w |
| left wheel | #111111 | x - 0.5 * w | y - 0.35 * w | 0.22 * w | 0.35 * w |
| right wheel | #111111 | x + 0.28 * w | y - 0.35 * w | 0.22 * w | 0.35 * w |
| left shine | #3a3a42 | x - 0.5 * w | y - 0.3 * w | 0.22 * w | 0.05 * w |
| right shine | #3a3a42 | x + 0.28 * w | y - 0.3 * w | 0.22 * w | 0.05 * w |
| body | color | x - 0.28 * w | y - 0.3 * w | 0.56 * w | 0.2 * w |
| exhaust | #333333 | x - 0.15 * w | y - 0.18 * w | 0.3 * w | 0.1 * w |
| light | #ff4040 | x - 0.04 * w | y - 0.27 * w | 0.08 * w | 0.05 * w |
| helmet | white | x - 0.08 * w | y - 0.45 * w | 0.16 * w | 0.15 * w |
| left post | #333333 | x - 0.24 * w | y - 0.52 * w | 0.05 * w | 0.24 * w |
| right post | #333333 | x + 0.19 * w | y - 0.52 * w | 0.05 * w | 0.24 * w |
| wing | color | x - 0.5 * w | y - 0.6 * w | w | 0.1 * w |
| left end | color | x - 0.5 * w | y - 0.6 * w | 0.05 * w | 0.2 * w |
| right end | color | x + 0.45 * w | y - 0.6 * w | 0.05 * w | 0.2 * w |

## drawCactus(x, y, h)

Rectangles again, in this order:

| part | color | left | top | width | height |
|---|---|---|---|---|---|
| shadow | #b98a45 | x - 0.35 * h | y - 0.03 * h | 0.7 * h | 0.06 * h |
| trunk | #2f6b3a | x - 0.1 * h | y - h | 0.2 * h | h |
| left arm | #2f6b3a | x - 0.4 * h | y - 0.7 * h | 0.12 * h | 0.35 * h |
| left elbow | #2f6b3a | x - 0.4 * h | y - 0.47 * h | 0.3 * h | 0.12 * h |
| right arm | #2f6b3a | x + 0.28 * h | y - 0.85 * h | 0.12 * h | 0.35 * h |
| right elbow | #2f6b3a | x + 0.1 * h | y - 0.62 * h | 0.3 * h | 0.12 * h |
| trunk shine | #5a9a62 | x - 0.07 * h | y - 0.96 * h | 0.05 * h | 0.9 * h |
| left shine | #5a9a62 | x - 0.38 * h | y - 0.67 * h | 0.03 * h | 0.28 * h |
| right shine | #5a9a62 | x + 0.3 * h | y - 0.82 * h | 0.03 * h | 0.28 * h |
