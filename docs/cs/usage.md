# Použití

Liberate hledá ukazatele do paměti arény, které by se mohly použít po jejím uvolnění. Ukazatele sleduje i přes volané
procedury a kontrolovaný kód není potřeba měnit. Metoda vychází z článku
[When Lifetimes Liberate](../when-lifetimes-liberate.pdf).

```
./build.sh          # sestaví build/liberate
./build.sh test     # spustí testy
build/liberate <adresář balíčku nebo soubor .odin> [-annotations:<soubor>]... [přepínače pro odin check]
```

Spouští se `odin` z `PATH`, který musí umět `-export-semantics` (dev-2026-12).

```odin
run :: proc() -> ^Node {
	arena: virtual.Arena
	a := virtual.arena_allocator(&arena)
	defer free_all(a)
	n := new(Node, a)
	return n // Error: the returned value may point to `arena`, which is freed on line 4
}
```

Hlášení jsou dvojího druhu:

- `Error`: ukazatel může přežít paměť, na kterou ukazuje.
- `Unverified`: nástroj kódu nerozumí nebo volaná procedura nemá ani tělo v kontrolovaném balíčku, ani
  [anotaci](annotations.md). Nejistá hodnota se pak považuje za neškodnou, takže chyby, které by z ní plynuly, se
  nehlásí. Když nejistá hodnota přišla z parametru, hlásí se u volajících, kteří předají lokální paměť.

Návratové kódy jsou 0 (nic nenalezeno), 1 (chyby), 2 (jen neověřený kód) a 3 (kontrola nemohla proběhnout).

## Jak to funguje

- Každá proměnná má množinu proměnných, na jejichž paměť se přes ni dá dostat. Paměť alokovaná z arény patří proměnné
  arény.
- Alokátor je obyčejná hodnota, takže `new(T, a)` dosáhne tam, kam `a`.
- Pole struktury se rozlišují, ale jen vnější: `a.b.c` a `a.b.d` jsou totéž. Pole, která se mohou překrývat, se
  nerozlišují, například v `#raw_union` nebo po přetypování ukazatele na jinou strukturu.
- Množiny jen rostou a procedura se prochází, dokud růst nepřestanou. Na pořadí příkazů nezáleží a control flow graf
  není potřeba.
- Aréna se uvolní na konci bloku, ve kterém je `defer free_all(a)`, nebo `free_all(a)` jako poslední příkaz. Za ním smí
  být jen `return` a další volání, která uvolňují arény. S blokem končí i lokální proměnné.
- Když ve vnořeném bloku následuje `return`, aréna se uvolní na konci procedury.
- Pro každou proceduru kontrolovaného balíčku se odvodí [anotace](annotations.md): kam tečou její parametry a které
  z nich uvolní. Volající ji použijí stejně jako napsanou. Rekurzivní procedury se opakují, dokud se něco mění.
- Ukazatel nejde uložit tam, kde by přežil svůj cíl. Toto pravidlo je přísnější než v článku.

## Omezení

- Arénu jde uvolnit jen na konci bloku nebo `defer`. Uvolnění uprostřed bloku se hlásí jako neověřené. Za prostředek se
  považuje i konec bloku `when` a uvolnění, za kterým je `break` nebo `continue`.
- Uvolnění `context.allocator`, `context.temp_allocator` nebo globální arény se hlásí jako neověřené.
- Procedury z jiných balíčků potřebují anotace, jejich těla se nekontrolují.
- Rozlišují se první dvě dereference parametru, všechny hlubší se považují za stejné, včetně polí.
- Všechny hodnoty z jedné arény se považují za jednu proměnnou, takže se nerozliší stejné pole různých hodnot.
- `free` a `delete` jednotlivých alokací se ignorují, stejně jako paměť, kterou po sobě nechá rostoucí pole nebo mapa.
- Anotacím se věří, s těly procedur se neporovnávají.
- Předpokládá se, že si volaná procedura neponechá pole vytvořené pro variadické argumenty.
- Paměť lokální arény, která se nikdy neuvolní, se považuje za ztracenou na konci bloku arény.
- Uložení jednoho parametru do paměti druhého se nehlásí ve volané proceduře, ale u volajících, kterým to vadí.
- Ukazatel na samotnou arénu nejde odlišit od ukazatele na arénu stejného typu, která je z ní alokovaná, takže použití
  po uvolnění arény se hlásí jako neověřené.
- Vlákna se neuvažují.
