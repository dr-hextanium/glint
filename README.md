# quickbar

a fast, minimal launcher for macOS. apps, clipboard history, a calculator that does units and rpn, and emoji, in one bar.

![the bar with app results](docs/images/apps.png)

native swift and appkit. no web view, no account, no dependencies, no menu bar icon.

## what it does

- **apps**: type a few letters, press enter. learns what you pick. a newly installed app can be opened right away.
- **clipboard history**: text, links, images, files and colors, with a preview. searchable, also by the text in images. pin what you want to keep.
- **calculator**: `2 3/8 + 1/4`, `20% of 80`, `5 km in miles`, `mean of 3, 5 and 10`, `5pm london in tokyo`, `10 usd to eur`.
- **dates**: `02/02/08 - today`, `days until 02/02`, `today + 2 weeks - 3 days`, `10 business days from now`, `age 02/02/2008`, `when is easter`. day and month in the order of your region.
- **emoji**: type `:cat`, pick with the arrows.
- **folders and trash**: open your home folders and whatever is in `~/dev`, add more in settings, empty the trash.
- **actions**: cmd+k on any result.

if the calculator is not sure what you mean, it says nothing instead of guessing.

![the time between two dates](docs/images/dates.png)
![a time in another city](docs/images/convert.png)
![clipboard history](docs/images/clipboard.png)
![emoji grid](docs/images/emoji.png)

## keys

| key | does |
|---|---|
| option+space | open the bar |
| cmd+shift+v | open clipboard history |
| enter | open, or copy an answer |
| cmd+enter | show an app in finder, paste an answer |
| cmd+k | all actions |
| cmd+, | settings, and quit |

both shortcuts can be changed in settings. cmd+shift+v replaces "paste without formatting" in other apps while quickbar runs.

## rpn

`3 4 + 2 *` is 14. the row shows how it was read, `(3 + 4) × 2`. fractions, units and functions work too: `1/3 1/4 +`, `5 km 300 m +`, `9 sqrt`.

type `rpn` and press enter to turn on rpn mode. it tries postfix first and shows the stack while you type. `rpn 3 4` uses it for one line. stack words: `dup` `swap` `drop` `over` `rot` `clear`, and `sum` `mean` `min` `max` `product` for the whole stack.

![an rpn calculation](docs/images/calculator.png)

## install

needs macOS 27, apple silicon and xcode 27.

```sh
git clone https://github.com/dr-hextanium/quickbar.git
cd quickbar
./build.sh          # or ./build.sh --adhoc without a signing certificate
./install.sh
open /Applications/Quickbar.app
```

nothing appears when it opens. press option+space.

with `--adhoc`, macOS asks for the permissions again after every build.

## permissions

each one is asked for when it is first needed.

- **clipboard**: to record what you copy. nothing is recorded before you allow it.
- **accessibility**: to paste into the app you came from. without it, quickbar only copies.
- **finder**: to empty the trash and show info windows.

## privacy

- text in the clipboard history is encrypted on disk, with the key in your keychain. images are plain files that only your account can read.
- copies that an app marks as secret are not recorded. some browser extensions do not mark passwords, so those are recorded like any text. you can ignore apps in settings.
- kept for 90 days by default, pinned items for good.
- the only network request is for exchange rates, about once a day, from ecb.europa.eu. it carries nothing about you.

## speed

p95 on an m4, release build, from the key event to the finished frame:

| | budget | 2026-12-27 | 2026-12-28, busy mac |
|---|---|---|---|
| open the bar | 25 ms | 2.2 ms | 14.4 ms |
| type a letter | 20 ms | 4.0 ms | 13.9 ms |
| search emoji | 20 ms | 3.0 ms | 11.0 ms |
| calculator answer | 20 ms | 3.1 ms | 10.6 ms |
| open clipboard history | 50 ms | 8.5 ms | 38.7 ms |
| search clipboard history | 20 ms | 3.7 ms | 11.5 ms |

the slowest of three runs on the 27th, and of two on the 28th while other apps kept about 5 of the 10 cores busy. the limits are set so that a busy mac meets them too.

measure it on your mac: quit quickbar, then, in the project folder, run `/Applications/Quickbar.app/Contents/MacOS/Quickbar --bench`. it takes over the screen for about a minute.

## development

```sh
swift test
```

tests stay off the screen, the network, the real clipboard and your data. a few need a display.

## credits

- places: [GeoNames](https://www.geonames.org), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), selected and shortened
- emoji and their names: Unicode and [Unicode CLDR](https://cldr.unicode.org), [license](THIRD_PARTY.md)
