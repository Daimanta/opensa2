# Trading

Cargo ships (`classLabel = "cargo_ship"`, AI `CargoShipProcess`, built at
the starbase, e.g. `fcargo`) trade between trading stations
(`classLabel = "trading_station"`).

## Route

- A cargo ship has a start station and a goal station. The player sets the
  goal by sending the ship to a trading station; the start is the nearest
  trading station of the ship's own team other than the goal
  (`TradingStation::GetNearestTradingStation`); computer players pick a
  random one (`GetRandomTradingStation`).
- It loads at the start and unloads at the goal, at each station's
  `cargoTransferRate` (50 per second), and goes round again.
- What it loads is its next cargo type (`m_nextCargoType`, the trade menu:
  `b_trad_dil`, `b_trad_lat`, `b_trad_met`, `b_tradcrew`, `b_trad_off`):
  0-3 dilithium, latinum, metal, crew from the team's stock, or 6 (the
  default) trade goods. It holds `m_maxResource` (500).

## Delivering (CargoShip::UnloadCargo)

- Resources go to the goal station's team and are registered as traded:
  `Team::RegisterDilithium/Latinum/Metal/CrewTrade(partner, amount)` on
  the ship's team. `GetLatinumTraded(team, partner)` reads the latinum
  total; `ShowTradesTo(team)` shows the "Sent to Team N" box
  (`Team::ShowTradeDataTo`, dilithium, latinum and metal).
- Trade goods pay when the hold is empty (`mGetCargoProfit`): with d the
  distance from the station they were loaded at, `floor(d / 10 + 0.5)`;
  times 0.1 under 1300 units, 0.2 under 3200; times 0.1 again if both
  stations belong to one team; times the goods' value (`cargoKey%d` /
  `cargoValue%d` of the loading station; 1 in opensa2 until read). The
  station's team keeps `percentTradeProfit` percent (15) of it, the ship's
  team gets the rest, both as latinum.

## opensa2

`World.orderTrade`, `setTradeCargo`, `updateTrade`, `traded`; mapview:
right-click a trading station with cargo ships selected, Trade menu on
the palette, the "Sent to Team N" box, the goods' names (`cargoKey%d`,
see info-panel.md). Not yet: the goods' values from
the stations' ODFs, computer players' cargo ships, biomatter cargo. The
Ferengi traders are in ferengi.md.

## Start and end stations (strade, etrade)

CargoShipProcess::Handle_New_Command (0x42c1c0):
- **START_TRADE** (AiCommand 0x22, `b_strade`, trade menu, a target):
  the clicked trading station becomes the start station
  (SetStartStation). Once the ship has a goal station too, it starts
  trading (command TRADE 0x24).
- **END_TRADE** (0x23, `b_etrade`): the clicked station becomes the goal
  (SetGoalStation). A ship carrying resources delivers them there
  (GIVE_RESOURCE 0x25); otherwise, with a start station, it trades.
- Both need a finished trading station, and both the ship's and the
  station's race must have `canTrade` (race ODF, Race +0x491, default 1;
  the Borg have 0).

opensa2: `World.orderTradeStart`, `orderTradeEnd`. Right-clicking a station
still sets the goal and picks the nearest own station as the start.

## Buying and selling (trading stations)

The trading station's trade menu has `b_buydil`, `b_buymet`, `b_selldil`
and `b_sellmet` (BUY_RESOURCE 0x28, SELL_RESOURCE 0x29; hotkeys
buy_dilithium D, buy_metal M, sell_* with Shift). The exchange rate is
Economy::GetDilithiumExchangeRate / GetMetalExchangeRate (0x4760a0),
0.7 for everyone.

- **Buy** (TradingStation::BuyResource 0x4be3d0): only if the station's
  race may trade. It costs 100 / 0.7 = 142.9 latinum for 100 dilithium or
  metal. Short of latinum, the computer voice says
  InsufficientLatinumToBuy (topic 0x33).
- **Sell** (SellResource 0x4be530): 100 dilithium or metal for 70
  latinum. Short of it: InsufficientDilithiumToBuy or
  InsufficientMetalToBuy (0x34, 0x35).
- Both count in the debriefing data (AddDataUsed 0xc-0xf; not in opensa2's
  Admiral's Log yet).

## Recycler (Borg)

`brecycle.odf` has `recycler = 1` and `recycleExchangeRate = .7`
(ShipyardClass +0x4b8). Its root buttons `b_recyclemet` and
`b_recycledil` (RECYCLE_METAL 0x37, RECYCLE_DILITHIUM 0x38; hotkeys M
and D) call Shipyard::RecycleResource (0x4bbed0). Metal becomes
dilithium and dilithium becomes metal: 100 / rate of the one (142.9)
for 100 of the other. Short of it, the computer voice says
InsufficientDilithiumToBuy or InsufficientMetalToBuy. Computer players'
recyclers exchange on their own (AIRecycleResources 0x4bbf80, class
ability 0x1000000, when Craft::NeedResourceExchange says so; not in
opensa2 yet).

opensa2: `World.buyResource`, `sellResource`, `recycleResource`.
