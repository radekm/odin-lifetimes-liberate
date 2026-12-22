# Použití

Liberate hledá ukazatele do paměti arény, které by se mohly použít po jejím uvolnění. Každou proceduru kontroluje
samostatně a kontrolovaný kód není potřeba měnit. Metoda vychází z článku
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
	return n // Error: the returned value may point to `arena`, which is freed by `defer` on line 4
}
```

Hlášení jsou dvojího druhu:

- `Error`: ukazatel může přežít paměť, na kterou ukazuje.
- `Unverified`: nástroj kódu nerozumí nebo volaná procedura nemá [anotaci](annotations.md). Nejistá hodnota se pak
  považuje za neškodnou, takže chyby, které by z ní plynuly, se nehlásí.

Návratové kódy jsou 0 (nic nenalezeno), 1 (chyby), 2 (jen neověřený kód) a 3 (kontrola nemohla proběhnout).

## Jak to funguje

- Každá proměnná má množinu proměnných, na jejichž paměť se přes ni dá dostat. Paměť alokovaná z arény patří proměnné
  arény.
- Alokátor je obyčejná hodnota, takže `new(T, a)` dosáhne tam, kam `a`.
- Množiny jen rostou a procedura se prochází, dokud růst nepřestanou. Na pořadí příkazů nezáleží a control flow graf
  není potřeba.
- Aréna se uvolní na konci bloku, ve kterém je `defer free_all(a)`. S blokem končí i lokální proměnné.
- Ukazatel nejde uložit tam, kde by přežil svůj cíl. Toto pravidlo je přísnější než v článku.

## Omezení

- Arénu může uvolnit jen poslední volání v `defer`. Uvolnění uprostřed bloku se hlásí jako neověřené.
- Uvolnění arény, která přišla od volajícího, se hlásí jako neověřené. Týká se to i `context.temp_allocator`.
- `free` a `delete` jednotlivých alokací se ignorují, stejně jako paměť, kterou po sobě nechá rostoucí pole nebo mapa.
- Anotacím se věří, s těly procedur se neporovnávají.
- Předpokládá se, že si volaná procedura neponechá pole vytvořené pro variadické argumenty.
- Paměť lokální arény, která se nikdy neuvolní, se považuje za ztracenou na konci bloku arény.
- Procedury se kontrolují nezávisle, takže uložení jednoho parametru do paměti druhého se ve volané proceduře nehlásí.
  Volající pro takové volání potřebuje anotaci.
- Vlákna se neuvažují.
