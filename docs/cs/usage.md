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
- `Unverified`: nástroj kódu nerozumí nebo volaná procedura nemá ani tělo, ani [anotaci](annotations.md). Nejistá
  hodnota se pak považuje za neškodnou, takže chyby, které by z ní plynuly, se nehlásí. Když nejistá hodnota přišla z
  parametru, hlásí se u volajících, kteří předají lokální paměť.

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
- Ukazatel uložený do pojmenovaného výsledku se považuje za vrácený, pokud se výsledek nenastaví znovu dřív, než se může
  vrátit: pozdějším `x = ...` nebo `return` s hodnotami, které nejsou ve vnořenějším bloku. `return` bez hodnot,
  `or_return` nebo `break` mezi nimi můžou vrátit starou hodnotu, kromě těla `if x == nil`, `if x == ""` a podobných
  podmínek, které znamenají, že v ní žádný ukazatel není.
- Proměnné s `@(static)` a `@(thread_local)` přežijí všechny arény procedury.
- Pro každou proceduru kontrolovaného balíčku a každou, kterou volá v jiných balíčcích, se odvodí
  [anotace](annotations.md): kam tečou její parametry a které z nich uvolní. Volající ji použijí stejně jako napsanou.
  Rekurzivní procedury se opakují, dokud se něco mění.
- Vypisují se jen problémy v kontrolovaném balíčku. Když je chyba nebo neověřený kód uvnitř závislosti, jsou neověřená
  volání, která k němu vedou, a hlášení říká, kde je první problém. Umlčí ho napsaná anotace volané procedury.
- `context` je skrytý parametr. Jeho změna platí do konce bloku, takže jeho obsah závisí jen na místě v kódu.
  `free_all(context.allocator)` a `free_all(context.temp_allocator)` se berou jako uvolnění kteréhokoli jiného parametru.
  `main` nemá volajícího, takže problémy s arénami, které uvolňuje, se hlásí přímo v ní.
- Dynamické pole nebo mapa bez alokátoru si vezme alokátor z `context` tam, kde roste. Když už může mít jiný a ten
  z `context` by nežil dost dlouho, je alokace neověřená.
- Po `runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()` se nová paměť z `context.temp_allocator` uvolní na konci bloku. Starší
  dočasné paměti se to netýká, ani té od volajících. Když jiný alokátor použitý pod guardem může být stejná aréna
  a není vyloučený pomocí `ignore = allocator == context.temp_allocator`, je neověřené volání, které oba předává.
- Ukazatel nejde uložit tam, kde by přežil svůj cíl, ledaže ho před uvolněním cíle vždy něco přepíše. Funguje to pro celé
  pole `p.f` struktury předané jako parametr `p`:

  ```odin
  prev := p.f
  defer p.f = prev // nebo později `p.f = prev`, když mezi tím není `return`, `or_return`, `break` ani `continue`
  p.f = &local
  ```

  Mezitím ukazatel vidí všechen kód včetně volaných procedur, takže se chyba hlásí tam, kde by se mohl zkopírovat jinam.
  Volání, která by ho mohla předat kódu, kterému nástroj nerozumí, jsou neověřená.

## Omezení

- Arénu jde uvolnit jen na konci bloku nebo `defer`. Uvolnění uprostřed bloku se hlásí jako neověřené. Za prostředek se
  považuje i konec bloku `when` a uvolnění, za kterým je `break` nebo `continue`.
- Uvolnění globální arény se hlásí jako neověřené, stejně jako uvolnění alokátoru z `runtime.default_context()` nebo
  alokátoru pod guardem.
- Alokátor schovaný ve struktuře, která se pod guardem předá jiné proceduře, se s hlídaným alokátorem neporovnává.
- Procedury s atributy `@(deferred_*)` jsou neověřené, kromě guardů popsaných [anotacemi](annotations.md).
- Paměť vrácená neověřenou procedurou má neznámou životnost. Uložení ukazatelů do ní je neověřené.
- Procedury bez těla, například z C, potřebují anotace.
- Procedury z jiných balíčků, které mají víc než 100 toků, se považují za příliš složité a jejich volání jsou neověřená.
  Stává se to hlavně v balíčcích s velkými rekurzivními procedurami, jako je `core:odin/parser`.
- Typy se exportují beze jména balíčku. Když balíček používá dva různé typy stejného jména, nástroj nerozumí ani jednomu
  z nich. Jejich pole rozlišuje jen při přístupu `a.b`, a to jen když žádný typ toho jména neobsahuje `using`.
- Závislosti v adresářích za symbolickými odkazy se neodvozují a potřebují anotace.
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
