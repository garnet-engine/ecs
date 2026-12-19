# garnet-ecs

Garnet engine entity component system framework, with actions

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     garnet-ecs:
       github: garnet-engine/garnet-ecs
   ```

2. Run `shards install`

## Usage

```crystal
require "garnet-ecs"
```

## Contributing

1. Fork it (<https://github.com/garnet-engine/garnet-ecs/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Stephen Belanger](https://github.com/qard) - creator and maintainer

## World and frame schedule

A `Garnet::World` owns live entities, generation-checked handles, typed
component stores, resources, events, states and plugins. Systems run in the
world's `Schedule`; a host plugin installs a `Driver` so `world.run` owns the
whole loop.

```crystal
struct Position < Garnet::Component
  getter x : Float32, y : Float32

  def initialize(@x = 0_f32, @y = 0_f32)
  end
end

struct Velocity < Garnet::Component
  getter dx : Float32, dy : Float32

  def initialize(@dx = 0_f32, @dy = 0_f32)
  end
end

world = Garnet::World.new
world.spawn(Garnet::Name.new("ship"), Position.new, Velocity.new(120, 0))

world.schedule.add(:update, name: "movement") do |w, seconds|
  w.query(Garnet::Mut(Position), Velocity) do |_entity, position, velocity|
    position.x += velocity.dx * seconds
    position.y += velocity.dy * seconds
  end
end

world.frame(1_f32 / 60_f32) # or install a host plugin and call world.run
```

### Components and mutation

Components are structs, so `entity[Position]` returns a copy. To change one:

- wrap the type in `Mut` in a query: `query(Mut(Position), Velocity)`;
- use `entity.mut(Position).x += 1` outside a query;
- or replace it: `entity << position.copy_with(x: 3)`.

Writes through `Mut` are immediate and record a new component revision.
Declaring a setter (`property`, `def x=`) on a component is a compile error,
because it could only change a discarded copy. Numbers passed to `copy_with`
and `Mut` field assignments convert to the field's type, so `position.x = 2`
works for a `Float32` field.

### Fast access to one entity

`entity.with(Mut(Body), Mut(Brain), Gait) { |body, brain, gait| ... }` (or
`world.with(entity, ...)`) checks membership once and yields writable views
of several components, like a single-entity query. Field writes through
`Mut` assign in place, so this costs about as much as a query write (a few
nanoseconds per field). `with?` returns `false` instead of raising when a
component is missing.

Store `entity.ref` (an `EntityHandle`) in components that point at other
entities, and resolve it with `handle.resolve?(world)` or `handle.alive?(world)`;
a destroyed entity's handle never resolves again, even if its slot is reused.

`entity.id` is a `UInt64` the world assigns when the entity joins it,
counting up from 1 and never reused within that world. Use it to key hashes
and in log lines (`entity.to_s` prints `Entity#42`); don't use `object_id`,
which the garbage collector can hand to a later object.

### Reading a component when you need it

`entity.component_ref(Health)` is a `ComponentRef`: a handle on one
component for code that reads state when it needs it rather than being told,
such as editor inspectors and UI controls bound to game values. `get?`
reads it, `set` writes it back, and `revision` is the World revision of its
last write. Every write through the World stamps a new one: `<<`,
`World#set`, `Mut` fields and in-place calls, including inside
`par_query`. So `changed_since?(seen)` is a cheap way to tell whether
it changed since you last looked, with nothing added to the write path.
`World#revision` is the latest revision issued.

### Structural changes in systems

Systems can create, destroy and reparent entities and add or remove
component types directly, and see the result immediately. Only changes made
while a query (or `with`) block is iterating are deferred, to the end of
that iteration, so stores never change under a running loop; a query whose
block raises discards the changes it queued. Use `world.spawn(...)` inside a
query: it returns a detached entity that is adopted when the query ends.
`world.commit` applies deferred changes early when called outside any query.

`world.keep_order(Seat)` makes removals of that type keep insertion order, so
queries driven by it visit entities in a stable order.

### Turning entities off

`entity.disable`, which adds `Garnet::Disabled`, turns an entity and its
whole subtree off:
- **Queries** (`query`, `first?`, `par_query`) skip it unless you pass
  `include_disabled: true`.
- **Node-local actions and systems** don't run on it.
- **The scene** doesn't draw it.

`entity.enable` turns it back on, though anything still under another
disabled ancestor stays off. `entity.enabled?` and `world.enabled?(entity)`
report the effective state.

The World keeps a `DisabledInHierarchy` marker on every entity that is off,
updating it as `Disabled` comes and goes and as entities move or are
spawned. Use `on_add` and `on_remove` on that marker to react to entities
turning off and on. Until something is disabled this costs a few hook
calls per move and one nil check per query.

### Selectors

A `Selector` picks entities out of a subtree by what they are: a `Name`
and component types they must have. `Garnet.selector` builds one from a
CSS-style string at compile time:
- `#boss` matches a `Name`;
- `.Enemy` requires the `Enemy` component, resolved where it's used, so a
  typo is a compile error;
- `:stunned` is shorthand for `.Stunned`. The macro's second argument
  gives a namespace for these states.

```crystal
arena.select(Garnet.selector(".Enemy:stunned")) { |enemy| show_stars(enemy) }
```

`select` (on an entity, or `world.select(root, selector)`) visits matches
now, like a query over a subtree.

A `SelectorTracker` follows matches over time. Give it a subtree and rules,
each a selector with a value of your choosing. Each `update` reports which
entities started or stopped matching which rules, and
`tracker.matches(entity)` lists an entity's rules from least to most
specific. Stylesheets in `garnet-ui` are built on it.

```crystal
tracker = Garnet::SelectorTracker(Effect).new(world, arena, [{Garnet.selector(".Enemy:stunned"), stars}])
tracker.update { |change| change.entered? ? start(change) : stop(change) } # in a system, each tick
```

Trackers only cost something while they exist. A tracker registers
`on_add` and `on_remove` hooks for the component types its selectors
mention, plus an `on_reparent` hook, and those hooks only note which
entities may have changed. Each update re-checks just those entities, and
the subtrees of any that moved. Writes to component values and other
component types cost nothing. Closing the tracker removes the hooks.

### Indexes

`world.index(Pickup) { |pickup| pickup.cell }` returns an `Index` that finds
entities by key (`index[key]`, `first?`, `each`, `count`, `includes?`). It
follows insertion, removal, destruction and `Mut` writes, catching up lazily
on lookup.

### Queries

`world.query(A, B, C, ...)` yields every entity holding all listed types, in
the order given. Filters:

- `has: {Player}` requires types without reading them;
- `without: {Frozen}` excludes entities holding any listed type;
- `changed: {Position}` keeps entities whose listed components changed since
  the running system last finished (every entity outside the schedule).

`world.first?(...)` returns the first match as a tuple, and `world.count(T)`
counts holders of one type. Queries iterate the smallest matching store.
Inserting, removing, reparenting and destroying requested inside a query
apply in request order when the outermost query finishes. Use `world.spawn(...)` to create
entities with components at any time; inside a query the entity is adopted at
the boundary.

### Resources, events and observers

- `world.add_resource(Score.new)`, `world.resource(Score)`,
  `world.resource?(Score)` and `world.resource(Score) { Score.new }` store one
  value per type. Prefer classes for resources systems mutate.
- `world.emit(Hit.new(3))` publishes an event. `world.events(Hit) { |hit| }`
  yields events the running system has not seen yet. Events remain readable
  for the frame they were emitted in and the next.
- `world.on_event(Hit) { |hit| }` observes every emission synchronously,
  for logs, tests and bridges that must not miss events.
- Events stay buffered until fixed-update systems have had a tick to read
  them, so a slow fixed step doesn't lose events emitted between ticks.
- `world.on_add(Health) { |entity, health| }` and `world.on_remove(Health)`
  observe insertion and removal, including adoption and destruction.

### Schedule

Each `world.frame(seconds)` (or `schedule.advance`) runs `Startup` once, then
`Input`, zero or more `FixedUpdate` ticks, `Update`, `PostUpdate`, `Audio`,
`PrepareRender` and `Render`. Lower `order` values run first; equal orders run
in registration order. `schedule.fixed_alpha` reports the fraction of a fixed
step carried into the next frame, for interpolation.

`schedule.add` accepts `name:`, `run_if:` and `in_state:`. Named systems can
be listed with `schedule.systems`, and toggled with `enable` and `disable`.
Set `schedule.profiling = true` to record each system's last duration.
`schedule.each_frame_timing { |timing| }` then yields each system's summed
time and run count for the latest frame (fixed updates may run several
times), without allocating, for profilers that sample every frame. Each
timing also says when the system's first run began (`started`, counted from
`schedule.frame_started`) and on which thread (`lane`: 0 for the World
thread, `n` for `Jobs` worker `n - 1` in a parallel batch), so profilers can
draw systems as timeline lanes.
Systems registered during a frame start after the current phase.

### Time scale and hit-stop

`world.time_scale` (the world's `TimeScale` resource, added on first use)
slows, freezes or hit-stops every system. Each World has its own, so several
headless Worlds in one process never share a scale; without the resource the
schedule runs unscaled. Its effective scale is `scale` times the strongest active
hit-stop, and each phase uses it like this:

| Phase | Delta the system receives |
|-------|---------------------------|
| `Update`, `PostUpdate` | scaled: animation, flipbooks, movement, gameplay |
| `FixedUpdate` | always `fixed_seconds`; scaled time decides how many ticks run, so slow motion runs fewer and a freeze none |
| `Input`, `Audio`, `PrepareRender`, `Render` | unscaled: input, UI, rendering |

```crystal
world.time_scale.scale = 0.5                            # half speed
world.time_scale.hit_stop(70.milliseconds)              # freeze for 70 ms of real time
world.time_scale.hit_stop(200.milliseconds, scale: 0.3) # slow to 30 %
world.time_scale.effective_scale                        # scale × strongest hit-stop
```

Hit-stops count down in unscaled time and start on the next frame.
Overlapping requests don't add up: the lowest scale wins while it lasts, and
each expires on its own. A frame that a hit-stop ends partway through is
scaled in proportion, so a 70 ms freeze lasts 70 ms at any frame rate.

Pass `delta: :scaled` or `delta: :unscaled` to `schedule.add` to override the
phase default, for example for a `PrepareRender` particle update that should
slow down, or an `Update` menu that shouldn't. `schedule.frame_seconds` and
`schedule.scaled_frame_seconds` report both durations of the current frame.

### Ordering systems

Within a phase, `before:` and `after:` order a system relative to other
systems or to sets, and `in_set:` adds it to named sets:

```crystal
schedule.add(:update, name: "move", in_set: "physics") { |w, dt| ... }
schedule.add(:update, name: "collide", in_set: "physics", after: "move") { |w, dt| ... }
schedule.add(:update, name: "camera_follow", after: "physics") { |w, dt| ... }
schedule.add(:update, name: "read_input", before: "physics") { |w, dt| ... }
```

Constraints take precedence over `order`. Among the systems free to run
next, the lowest `order` goes first, then the earliest registered. Names
that match nothing are ignored, so a system can order itself against a
plugin that may not be installed. A cycle raises `World::Error` naming its
systems the next time the phase is resolved, which happens when the phase
runs or when you call `schedule.systems`. `schedule.systems` lists systems
in the resolved order, with their sets and constraints.

### Parallel systems

`schedule.parallel = true` runs consecutive systems whose `reads:` and
`writes:` don't conflict at the same time, on the world's `Jobs` workers
(`schedule.batches(phase)` shows the groups). A system without
declarations always runs alone.

Systems in a parallel group follow `par_query`'s rules:
- They may query and write through `Mut` on the types they declared, and
  read resources and events.
- Structural changes, `World#set`, `World#emit` and a nested `par_query`
  raise. Put that work in an undeclared system.
- Each system's declarations and `changed:` baseline are checked on its own
  thread.
- All of a group's writes share one revision, so the outcome doesn't depend
  on thread timing.

Worker threads exist only in `-Dpreview_mt` builds. Without them, or with
`Jobs.new(0)`, systems run one at a time as usual.

### States

```crystal
enum Mode
  Title
  Playing
  Paused
end

world.add_state(Mode::Title)
world.state(Mode).on_enter(Mode::Playing) { |w| load_level(w) }
world.schedule.add(:update, in_state: Mode::Playing) { |w, dt| play(w, dt) }
world.state(Mode).push(Mode::Paused) # pauses Playing without exiting it
world.state(Mode).pop                # resumes Playing
```

Transitions apply at the start of the next frame and call `on_enter`,
`on_exit`, `on_pause` and `on_resume` hooks. Menus that must draw and handle
input on the new screen in the same frame use `set!`, `push!` and `pop!`,
which apply (and run the hooks) before returning.

(Avoid naming a state enum `Screen` in files that include `Garnet::Prelude`,
which uses that name for the render surface.)

### Plugins and running

A plugin includes `Garnet::Plugin` and implements `build(world)`. Systems,
observers and state hooks registered during `build` belong to the plugin and
close when it is removed or the world closes. Declare dependencies with
`world.require_plugin(Other)`.

`world.run` hands control to `world.driver`, which host plugins install, and
closes the world when the driver returns. `world.exit` asks the driver to stop.
`Garnet::HeadlessDriver.new(frames: 120)` runs a world without a platform for
tests, servers and offline tools.

### Inspection

`world.roots`, `world.each_entity`, `world.each_component(entity)`,
`world.component_types`, `world.find?(name)` and `Garnet::Name` support debug
overlays and editor tooling.

Legacy entity-local actions and systems still run for detached trees and for
attached entities through the `garnet.entity_updates` system. Prefer world
systems for new gameplay.

## Gameplay: time, timers, tweens and scripts

`require "garnet-ecs/gameplay"` adds the helpers almost every game needs. It
depends on `garnet-animation` for easing and interpolation. The first call to
any helper installs the `Garnet::Gameplay` plugin; add it yourself
(`world.add_plugin(Garnet::Gameplay.new)`) if you want it present up front.

### Clocks and game time

Every timer, tween and script runs on a `Garnet::Clock`:

| Clock    | Phase         | Delta                                  | Use for                          |
|----------|---------------|----------------------------------------|----------------------------------|
| `:frame` | `Update`      | frame delta × `GameTime#scale` (default) | most gameplay and presentation |
| `:fixed` | `FixedUpdate` | fixed step × `GameTime#scale`          | lockstep simulation and physics  |
| `:real`  | `Update`      | unscaled frame delta                   | menus and UI while paused        |
| `:manual`| none          | whatever the owning system passes to `tick` | AI counters that only run in some states |

```crystal
world.game_time.scale = 0.25 # slow motion for :frame and :fixed
world.game_time.pause        # stops them; :real keeps running
world.game_time.resume
world.game_time.elapsed      # scaled Time::Span; also real_elapsed, fixed_elapsed, delta
```

`GameTime#scale` and `#pause` only reach gameplay clocks. They sit on top of
`world.time_scale` (see [Time scale and hit-stop](#time-scale-and-hit-stop)),
which scales every system: `:frame` time is scaled by both, `:fixed` ticks
run at the world scale's rate and advance by the game scale, and `:real`
ignores both.

The plugin's systems are `gameplay.time` (`Input`), `gameplay.fixed`
(`FixedUpdate`), and `gameplay.timers`, `gameplay.scripts` and
`gameplay.tweens` (`Update`, orders -1000, -900 and -800). Systems at the
default order 0 see the results and events from the same frame.

### Delayed and repeating callbacks

```crystal
world.after(2.seconds) { |w| w.emit(SpawnBoss.new) }
spawner = world.every(500.milliseconds, times: 10, owner: arena) { |w| spawn_enemy(w) }
spawner.enabled = false # pause
spawner.close           # cancel
```

Both return a `Garnet::Registration`. `every` fires once per elapsed interval
even in a long frame, starts after one interval unless `immediately: true`,
and stops after `times:` calls. An `owner:` entity cancels the callback when
destroyed. Callbacks scheduled inside `Plugin#build` belong to that plugin.

### Timer, Cooldown and Lifetime components

```crystal
world.spawn(Garnet::Timer.new(3.seconds, repeat: true, tag: "wave"))
world.events(Garnet::TimerFinished) { |event| spawn_wave if event.tag == "wave" }

player << Garnet::Cooldown.new(250.milliseconds, tag: "fire")
spawn_bullet if fire_pressed && player.mut(Garnet::Cooldown).trigger

world.spawn(Spark.new, Garnet::Lifetime.new(400.milliseconds)) # destroyed after 0.4 s
```

- `Timer` reports `elapsed`, `remaining`, `progress`, `finished?` and
  `just_finished?`; `pause`, `resume` and `reset` through `entity.mut(Timer)`.
  It emits `TimerFinished(entity, tag)` per completed cycle.
- `Cooldown` is ready on creation (unless `ready: false`); `trigger` returns
  whether it was ready and restarts it. It emits `CooldownReady(entity, tag)`.
- `Lifetime` emits `LifetimeExpired(entity)` and destroys the entity and its
  descendants. Its `progress` is handy for fading out.

All three take `clock:`, and default to `:frame`.

### Components that expire

`entity.expire(Stunned, after: 2.seconds)` removes the entity's `Stunned`
component once the time is up, and emits `ComponentExpired(entity, type)`.
It works with any component, so state that should only last a while
(a stun, an invulnerability window, a UI highlight) can just be a component
with an expiry. Each component has its own countdown in the entity's
`Expiry` component. `progress(Stunned)` runs from 0 to 1 for fading, and
`remaining(Stunned)` gives the time left. Expiring a component again restarts
its countdown. `clock:` defaults to `:frame`, while `:real` keeps counting when
game time is paused. Removing the component some other way drops its entry,
and `Expiry` goes when its last entry does.

### Several timers on one entity

`Timer` is one component per entity. For several named countdowns use
`Garnet::Timers`, which holds up to eight keys inline:

```crystal
hunter.timers[:ward].start(9.seconds)
hunter.timers[:wound].start(0.42) # seconds
hunter.timers[:ward].remaining    # Time::Span; also remaining_seconds, progress, elapsed
hunter.timers[:ward].running?     # also finished?, just_finished?, paused?
hunter.timers[:ward].pause        # also resume, reset, stop
world.events(Garnet::TimersFinished) { |event| expire(event.entity) if event.key == :ward }
```

`entity.timers[key].start` adds the component on first use. Each key has its
own `clock:` and may repeat (`repeat: true`). Inside a query use
`Mut(Garnet::Timers)` with the key-taking forms (`timers.start(:ward, 2.seconds)`,
`timers.remaining(:ward)`). The component is a plain value, so copies never
share state and writes mark it changed.

A keyed `Timers` component was chosen over a generic `Timer(Tag)`: one
component type means one store, one query in `gameplay.timers` and no
per-tag registration, while `Timer(Tag)` would need a store and a system per
instantiation and a type per key.

### Manual clocks

`clock: :manual` timers never advance on their own. The system that owns
them decides when time passes:

```crystal
actor.timers[:attack].start(0.38, clock: :manual)
# in the AI system, only while hunting:
actor.timers.tick(dt) # emits TimersFinished for manual keys that finish
actor.timers[:attack].running?
entity.mut(Garnet::Timer).tick(dt) # Timer, Cooldown and Lifetime: returns the result, no event
```

Manual ticks subtract the same value from the same remaining time a
hand-written `counter -= dt` would, so replacing such counters keeps
results identical; remaining time stops at zero instead of going negative.
A manual `Lifetime` does not destroy its entity. `after`, `every`, tweens
and scripts raise `ArgumentError` for `:manual`.

### Tweens

```crystal
ship.tween(Transform, to: {x: 100, scale_x: 2}, over: 300.milliseconds, ease: :out_cubic)
door.tween(Door, by: {angle: 90}, over: 1.second, delay: 200.milliseconds)
lamp.tween(Light, to: {intensity: 0}, over: 2.seconds, repeat: Garnet::Tween::FOREVER, yoyo: true)
logo.tween(Sprite, from: {alpha: 0}, to: {alpha: 1}, over: 1.second,
  ease: Garnet::Animation::CubicBezier.new(0.25, 0.1, 0.25, 1.0), tag: "intro")
```

`entity.tween` (or `world.tween(entity, Type, ...)`) interpolates any named
fields of a component: floats, integers (rounded), `Garnet::Color`, math
vectors, `Garnet::Math::Quaternion` (slerp), and any type with
`lerp(other, Float32)`. Numbers convert to each field's type. Start values are
read when the delay ends, so delayed and sequenced tweens chain naturally;
`from:` overrides them. `by:` targets are offsets from the start values.

- `ease:` takes a `Garnet::Animation::Ease` symbol (`:out_back`,
  `:in_out_sine`, `:smoothstep`, ...) or any `Animation::Easing`.
- `repeat:` counts extra cycles; `yoyo: true` plays alternate cycles backwards.
- The returned `Garnet::Tween` supports `close`, `paused = true`,
  `finished?`, `on_finish { }`, `id` and `tag`.
- Completion emits `TweenFinished(id, entity, tag)`; closed tweens do not.
  Ids come from the world's `Tweens` when a tween starts (a group's children
  when the group starts), so the same simulation numbers its tweens the same
  way in every world.
- A tween closes itself when its entity is destroyed or loses the component.
  `entity.cancel_tweens(tag)` and `world.tweens.cancel(tag)` cancel in bulk.
- When tweens write the same field, the most recently started one wins.

Tween values that are not components with a block:

```crystal
world.tween(1.second, ease: :in_out_sine) { |t| world.resource(Fade).alpha = t.to_f32 }
world.tween(from: Garnet::Color::BLACK, to: Garnet::Color::WHITE, over: 500.milliseconds) do |color|
  world.resource(ClearColor).value = color
end
```

Groups have their own delay, repeat, yoyo and easing over the group playhead:

```crystal
world.tween_sequence(repeat: Garnet::Tween::FOREVER) do |s|
  s.tween(coin, Transform, by: {y: -8}, over: 200.milliseconds, ease: :out_quad)
  s.tween(coin, Transform, by: {y: 8}, over: 200.milliseconds, ease: :in_quad)
  s.call { |w| w.emit(Bounced.new) } # runs each time the playhead passes
  s.parallel do |p|
    p.tween(coin, Sprite, to: {alpha: 0.5}, over: 100.milliseconds)
    p.wait 300.milliseconds

### Scripts

Scripts sequence waits, tweens and callbacks for cutscenes, intros and
tutorials:

```crystal
world.script(tag: "intro") do |s|
  s.wait 1.second
  s.tween(logo, Sprite, to: {alpha: 1}, over: 500.milliseconds, ease: :out_quad)
  s.parallel do |p|
    p.tween(camera, Camera, to: {zoom: 2}, over: 2.seconds)
    p.sequence do |q|
      q.wait 1.5.seconds
      q.emit(PlayStinger.new)
    end
  end
  s.race do |r|
    r.wait 5.seconds
    r.wait_for(SkipPressed)
  end
  s.wait_until { |w| w.resource(Fade).done? }
  s.call { |w| w.state(Screen).set(Screen::Title) }
end
```

The block runs once to build a list of steps; put side effects in `call`.
Steps are `wait`, `wait_frames`, `wait_until`, `wait_for(Event) { |e| filter }`,
`call`, `emit`, the three `tween` forms and `tween_sequence` (each waits for
the tween), `sequence`, `parallel` (wait for all branches), `race` (continue
when the first branch finishes) and `repeat(times = nil)`. Time left over
when a step ends mid-frame carries into the next step, so long scripts don't
drift. An endless `repeat` whose iteration takes no time yields until the
next frame.

`entity.script { }` (or `world.script(owner: entity)`) closes the script when
the entity is destroyed. The returned `Garnet::Script` supports `close`,
`paused = true` and `finished?`; completion emits `ScriptFinished(id, tag)`,
with ids numbered per world as for tweens.
A script that raises is closed and the error propagates out of the frame.

Scripts are step lists rather than fibers. They need no stack per script, run
deterministically inside the `gameplay.scripts` system on the world's thread,
raise like any other system, can be closed between any two steps, and never
interact with Crystal's fiber scheduler or IO. The cost is that control flow
is expressed with `repeat`, `race` and `wait_until` instead of plain loops.

## Threading

Game code is single-threaded by default and the `World` is not thread-safe.
Threading comes from three opt-in tools that keep the simulation
deterministic. Compile with `-Dpreview_mt -Dexecution_context` to run them on
worker threads; without those flags they run inline with the same results
and errors. See `docs/threading.md` for the research, benchmarks and
integration plans.

Several worlds can run at once, each used by one thread at a time: for
example simulated network peers stepped on `Jobs` workers (see
`garnet-net`'s `PeerSession`). Nothing a world owns is shared, and the one
process-wide table (dense component type ids) is safe to use from any
thread.

### Jobs

`Garnet::Jobs` is the one shared, bounded worker pool. `world.jobs` returns
the World's pool (install one with `world.jobs = Garnet::Jobs.new(4)` or
`world.add_plugin(Garnet::JobsPlugin.new(workers: 4))`), otherwise
`Garnet::Jobs.shared`. Subsystems use it instead of starting their own threads.

```crystal
jobs = world.jobs
jobs.parallel_for(images.size, chunk_size: 4) do |range, _chunk|
  range.each { |index| decoded[index] = decode(images[index]) }
end

future = jobs.submit { parse(File.read(path)) } # Jobs::Future
model = future.wait                             # re-raises the job's exception

batch = jobs.dispatch(count, chunk_size: 64) { |range, _| work(range) }
# ... overlap other work ...
batch.wait
```

Waiting never deadlocks: a thread that waits for unstarted work runs it
itself, and `submit` runs the job inline when the queue is full.

### Parallel queries

`world.par_query` takes the same types and filters as `query`, plus
`chunk_size:`, and runs the block on the job pool:

```crystal
world.schedule.add(:update, name: "integrate") do |w, dt|
  w.par_query(Garnet::Mut(Position), Velocity, without: {Frozen}) do |_entity, position, velocity|
    position.set(x: position.x + velocity.dx * dt, y: position.y + velocity.dy * dt)
  end
end
```

Tweens are stored as type-erased records (one class per component type and
field set) in per-clock lists, so one system drives any number of component
types without per-type registration, and advancing allocates nothing. On an
Apple M5 Max in `--release`, 10,000 active three-field component tweens take
about 0.15–0.23 ms per frame (15–23 ns each), and 10,000 block tweens about
0.08–0.10 ms. `CubicBezier` easing costs more (about 0.1 µs per sample) because it
solves the curve by bisection. Reproduce with
`crystal run --release ecs/spec/bench/tweens.cr`.

### Pipelines and command queues

`Garnet::Pipeline(T)` hands one immutable value per frame to a consumer on its
own thread while the World simulates the next frame. These primitives live in
the dependency-free `garnet-jobs` shard; `require "garnet-ecs"` loads it. It has back-pressure
(`depth: 1` or `2`), `flush`, `close`, and reports consumer failures back on
the World thread. `Garnet::CommandQueue(T)` is a lock-free single-producer,
single-consumer ring for World-to-owner commands, safe to drain from a native
real-time callback.

```crystal
render = Garnet::Pipeline(FrameSnapshot).new("render", depth: 1,
  setup: -> { renderer = build_renderer_on_this_thread; nil }) { |frame| submit(frame) }
world.schedule.add(:render) { |w, _| render.push(snapshot(w)) }
```

### Frame boundary, deferred releases and the GC policy

Drivers call `world.frame_boundary` after each frame has been handed to the
presenter. It first runs native releases that GC finalizers deferred to the
World thread (`Garnet::ReleaseQueue`; finalizers never call thread-affine
native code themselves), then lets an installed `Garnet::GCPolicy` decide
whether to collect. Without a policy, Boehm behaves exactly as before; only
`world.request_collect` is served.

```crystal
world.add_plugin(Garnet::GCPolicy.new)   # or App::Desktop.new(gc_policy: Garnet::GCPolicy.new)
world.request_collect(unmap: true)       # after a level unload: collect at the boundary, return pages to the OS
```

| Knob | Default | Meaning |
| --- | --- | --- |
| `mode` | `FrameBoundary` | `FrameBoundary` turns bdwgc's automatic collection off (`GC_set_disable_automatic_collection`, never `GC.disable`) and collects only at the boundary. `Automatic` leaves bdwgc in charge and only serves requests and telemetry. |
| `free_space_divisor` | `nil` (bdwgc's 3) | Threshold is `2 × live heap after the last collection / divisor` (at least `min_threshold`); 2 trades a larger heap for fewer collections. |
| `min_threshold` | 8 MB | Smallest threshold. |
| `native_pressure_limit` | 64 MB | Native bytes released or orphaned (`GCRuntime.note_native`, reported by renderers' release lists and native shards) that force a collection on their own. They also count toward the threshold. |
| `max_deferred_frames` | 4 | A collection waits while the `Jobs` pool has queued or running work (`Jobs#idle?`), at most this many boundaries. |
| `hard_limit_factor` / `valve_interval` | 4.0 / 2 ms | Safety valve: an allocation-free watchdog thread re-enables automatic collection when bytes since the last collection exceed `factor × threshold` (a loading frame); the next boundary turns it off again. `valve_interval: nil` disables it. |
| `start_markers` | true | Starts bdwgc's parallel markers at install; otherwise they start only with the first Crystal thread. Cap them with `GC_MARKERS` in the environment (fixed when the collector initializes; the iOS host sets `cores - 2`). |

`policy.pauses` (and `Diagnostics` samples `:gc_collection`, counters
`:gc_collections` and `:gc_pause_us` from `HostDriver`) report collection and
stop-the-world times recorded by a non-allocating bdwgc event callback. See
`docs/gc.md` for the measurements, and never add incremental mode, time limits,
per-frame `GC.collect` or `GC.disable` around frames.

### Access declarations

`schedule.add(:update, name: "move", reads: {Velocity}, writes: {Position})`
records what a system touches. `schedule.systems` exposes it as
`SystemInfo#access`, and while the system runs, queries and component access
outside the declaration raise. Declarations are validated at compile time
(tuples of types, no duplicates, no `Mut`). The schedule still runs systems
one at a time; `schedule.batches(phase)` and `Access#conflicts_with?` show
which systems a future concurrent executor could overlap.


## Legacy entity-local actions and systems

`Garnet::Action` (and `Garnet::Actions::Sequence`, `Parallel`, `Delay`,
`Interval`, `Instant`, `Lambda`, `Kill`), entity-local `Garnet::System` and
`PriorityQueue` predate the world schedule. They run per entity with
`Float32` seconds through the `garnet.entity_updates` system and remain for
existing code, but new code should use:

| Legacy                                   | Replacement                                         |
|------------------------------------------|-----------------------------------------------------|
| `Actions::Delay`, `Actions::Sequence`    | `world.script { \|s\| s.wait ...; s.call { } }`       |
| `Actions::Parallel`                      | `s.parallel { }` in a script, or `world.tween_parallel` |
| `Actions::Interval` / per-frame lambdas  | `world.every`, `Timer`, or a world system            |
| `Actions::Kill`                          | `Lifetime` or `world.destroy`                        |
| `Actions::Lambda` interpolation          | `entity.tween` or `world.tween { \|t\| }`             |
| entity-local `System` and `PriorityQueue`| `world.schedule.add(..., name:, order:)`            |

`Garnet::Animation`'s `Sequence`, `Parallel`, `Repeat` and `Timeline` cover
the same composition with `Time::Span` durations for signal-driven animation.

The block may read the components it receives and write only through its
`Mut` parameters. Structural changes, `set`/`<<`, `mut`, `emit`, resource
changes, queries and nested `par_query` raise `World::Error` inside it, with a
message that names the fix. These checks also apply when a small store runs
sequentially. All `Mut` writes in one call share one revision reserved before
the block starts, so `changed:` filters behave as after `query`. Stores
smaller than `jobs.sequential_threshold` (8192) run on the calling thread.
Use `par_query` for per-entity work of roughly 100+ floating-point operations
(pass `chunk_size: 256` to parallelize from about 1k entities), or for light
work over more than about 8k entities. For trivial updates of a few thousand
entities, such as `position += velocity`, `query` is as fast or faster. See
`docs/threading.md` for measurements.

For a live debugger, set `schedule.system_probe` to a callback accepting
the system name, phase and a boolean (true before dispatch, false after
success). The callback runs outside system access restrictions. Attaching
it serializes dispatch for inspection. Set it to nil to resume normal
scheduling. Deferred commands flushed after the phase are outside the pair.

For field-level diagnostics, `World#write_probe` observes replacement
and mutation values for one entity and component type. Writes through
`Mut#set` include the source location. A schedule site
identifies the registering file and line. The callback can run on a worker.
Read the supplied value only and synchronize shared state. For owner-thread
snapshots, `Schedule#boundary_probe` brackets a system or a complete parallel
group (nil site). Neither hook changes parallel scheduling. Clear both
when detaching. Structural edits may be visible only at a later boundary.
