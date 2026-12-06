# Hot reloading

Edit an app's code, save, and the running app shows the change: the same
process, the same windows, the same state. macOS on Apple silicon; elsewhere
the flag is accepted and does nothing.

```sh
zig build                                          # the app
zig build hot --watch                              # its code as an object, again on every save
zig-out/bin/counter --nanoui-hot=zig-out/hot/counter.o   # in another terminal
```

```
nanoui: hot reloading from zig-out/hot/counter.o
nanoui: hot reload 1 in 63 ms: 1 views on new code
```

Every example has such a step, `hot-<example>` (`hot` is the counter's). The
gallery, with its pages in a dozen files:

```sh
zig build hot-gallery --watch
zig-out/bin/gallery --nanoui-hot=zig-out/hot/gallery.o
```

The app may be started before the object, or its folder, has ever been
built: the first one that appears is loaded. The same after the folder is
deleted while the app runs: the next build's object is loaded.

An app needs no code for it. Its build gets one step:

```zig
const nanoui = @import("nanoui");   // build.zig's own import of the package

const hot = nanoui.hot.object(b, exe);   // once exe has all its imports
b.step("hot", "Build the object the app hot reloads from").dependOn(&hot.step);
```

`NANOUI_HOT=PATH` in the environment does what `--nanoui-hot=PATH` does, for
an app that reads its own command line and refuses flags it does not know.

## Without a window

With `--nanoui-snapshot` the PNG follows the code: it is written once the
view has settled and again after every reload, until `--nanoui-wait` is over.
The app runs hidden meanwhile, its event loop going.

```sh
zig-out/bin/counter --nanoui-hot=zig-out/hot/counter.o --nanoui-snapshot=/tmp/c.png --nanoui-wait=3600
```

## How it works

`hot.object` compiles the program's own root module a second time, as a
relocatable object (`<prefix>/hot/<name>.o`): the same modules, so the same
functions and variables under the same names, without what the program links
(C sources, libraries: the program has those already).

The running app watches that file (libdispatch, no polling). When it
changes, `src/hot/link.zig` links the object into the process:

- **Code and constants are new.** They are copied into fresh memory near the
  program, and every reference in them is resolved there.
- **Variables are the program's own.** A global or a thread-local in the
  object is not loaded: its name is looked up in the running program's
  symbol table, and the new code uses the variable the old code uses. That
  is what keeps the state. A variable the program never had (one the edit
  added) is the object's, and later reloads share it.
- **What the object does not define is the program's**: nanoui's runtime,
  C libraries, system frameworks (`dlsym`).

Nothing already loaded is overwritten or unmapped, so code that is running
on any thread keeps running. Each window's `ui.View` is then pointed at the
newest function of the same name as the one it was made from and drawn
again; a view is built from its root on every frame, so everything it calls
is the new code from that frame on. A window opened after a reload, by code
from before it, starts on the newest code too.

### Where the code goes

An arm64 branch reaches 128 MB and an `adrp` 4 GB, and a program has about
1.4 GB of free addresses after it before the system's shared libraries.

- A call that does not reach its target goes through a stub
  (`src/hot/fixup.zig`). There is a table of stubs before the code and one
  after it, so a load of more than 128 MB of code still reaches one.
- While there is room near the program, the code is put there and addresses
  the program's variables directly.
- After that the code goes wherever the kernel has room, and an address the
  code cannot reach is read from a slot beside it: `adrp` + `add` becomes
  `adrp` + `ldr` of the slot (`src/hot/relocate.zig`). That needs the
  address to be taken with an `add`, which Zig's own arm64 backend always
  does. LLVM also loads and stores straight off the `adrp`; a reload of such
  an object is refused once the near room is used up, and says so. A small
  app reloads thousands of times before that; restart then.

### An object a compiler keeps up to date

`zig build hot -fincremental --watch` with Zig's own backend rewrites the
object in place in well under a second, and such an object does not list
each relocation once: every write appends its relocations to those of all
the writes before and sorts the table again. The older entries are wrong
(their symbol numbers are an older table's, and some are for code that has
moved). `src/hot/fresh.zig` keeps the table of the object linked last; what
a newer table has at an address is what it had there before, then this
write's own entries, and only those are applied.

Without the table from before (the app was started on an object already
written several times), the last entry at each address is taken, each is
checked against the instruction it is for, and one that does not fit is left
out. The reload says so, and how many: restart the watch build then for an
object written once, or if the app misbehaves.

Applying a relocation is idempotent either way: what it adds to is read
from the object's bytes, never from memory already patched.

## What needs a restart

- **A changed type that live values have.** A field added to the app's
  state struct, a different size for a global: the new code would read the
  old memory with the new layout. The reload says when a global's size
  grew; it cannot see a struct on the heap.
- **A new thread-local variable.** Threads already running have no storage
  for it. The reload is refused and says which.
- **Code that only runs once.** `main`, a window's options, a menu's
  template: they ran already.

## What stays old

A function pointer stored before the reload still calls the code it was
taken from, which stays loaded and correct: a callback kept in the app's
state, a thread's entry, an allocator's table. `nanoui.hot.remap(f)` gives
the newest version of `f` for the ones worth following.

Constants are per load: a pointer to one taken before a reload points at the
old copy, which stays valid.

## Cost

A reload takes about as long as copying the code: 63 ms for the counter
example. Alchemist's editor is 154 MB of code in a 388 MB object: 0.2 to
0.3 s to link, and about a second from saving a file to the frame drawn by
the new code, with a compiler that rebuilds the object incrementally.

Each reload keeps the loads before it mapped, so a long session grows by the
size of the app's code and constants per reload (about 190 MB for that
editor, 1 MB for the counter). The new code has no unwind tables or debug
information of its own: a stack trace through it shows addresses.

## Tests

`zig build test-hot` (part of `zig build test` on an Apple silicon Mac)
builds `src/hot/fixture/`: a program that links later versions of one of
its own modules into itself and checks what each sees: the program's
variables, a thread-local, a variable an edit added, constants, functions by
name, a function an edit removed, and a version it has to refuse.
`src/hot/object.zig`, `fixup.zig`, `fresh.zig` and `mem.zig` have unit tests
of their own, and `src/hot.zig` one for a watch that starts before the
object's folder exists.
