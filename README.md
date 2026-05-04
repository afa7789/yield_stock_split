# yield_stock_split

Biblioteca Solidity (Foundry/Forge) que adiciona, em qualquer ERC20, **yield
programável** + **desdobramento e agrupamento de ações** instantâneos.

Inspirada em coisas como stETH (rebase via índice) e nas operações que bolsas
de verdade fazem com ações (split / reverse split). Ela responde a três
problemas que num ERC20 tradicional são caros ou impossíveis:

1. **Yield contínuo no token** sem ter que iterar holders.
2. **Múltiplos yields acumuláveis com data de início e fim** — pra rodar
   bônus/promoções que se sobrepõem ou se sucedem.
3. **Dobrar ou reduzir o saldo de todo mundo numa transação só**, em qualquer
   dia, em qualquer ordem — sem migrar token, sem snapshot, sem cooldown.

E o ponto comum, que é o que faz tudo isso ser viável: **nenhuma operação
itera holders.** Toda escrita é O(1) ou O(programas). Não importa se o token
tem 10 ou 10 milhões de carteiras — o limite de gas deixa de ser problema
porque o problema deixa de existir.

---

## Quick start

```solidity
// Solidity ^0.8.24
import {YieldToken} from "yield_stock_split/YieldToken.sol";

YieldToken token = new YieldToken("Yield", "YLD", manager);

// 1. Emite 1000 tokens pra alice (todo mundo já existe? só mintar mais)
token.mint(alice, 1_000e18);

// 2. Programa de yield: 5% a.a. por 1 ano
uint128 r = token.APYBpsToRate(500);
token.addYieldProgram(uint64(block.timestamp), uint64(block.timestamp + 365 days), r);

// 3. Yield extra acumulável: +3% a.a. só nos próximos 30 dias
//    (durante a sobreposição os saldos rendem 5% + 3% = 8%)
token.addYieldProgram(uint64(block.timestamp), uint64(block.timestamp + 30 days),
                      token.APYBpsToRate(300));

// 4. Desdobramento de ação 2:1 — todo saldo dobra, em uma tx
token.applySplit(2, 1);

// 5. Agrupamento 1:2 — todo saldo cai pela metade, em uma tx
//    (pode ser hoje, amanhã, ou cinco minutos depois do split anterior)
token.applySplit(1, 2);
```

Custo de cada uma dessas operações em gas: **constante**, independente de
quantos holders o token tem.

---

## Como ela é estruturada (estilo OpenZeppelin)

```
src/
  ERC20YieldSplit.sol     <- biblioteca abstrata. ERC20 base + yield + split.
                             Sem access control. Hooks internos.
  YieldToken.sol          <- exemplo concreto: liga a base num único `manager`.
test/
  ERC20YieldSplit.t.sol   <- testes mostrando integração estilo biblioteca
                             (ex: subclasse com dois papéis owner/treasurer)
  YieldToken.t.sol        <- testes do exemplo concreto, cobrindo todos os
                             cenários da biblioteca via API pública
```

A separação é igual o padrão da OpenZeppelin: `ERC20YieldSplit` é a
**abstração reutilizável**; `YieldToken` é uma das infinitas formas de ligar
ela em access control. Você pode herdar a base e plugar seu sistema favorito
(Ownable, AccessControl, multisig, DAO, governor, timelock — o que for).

### Hooks internos que você expõe pra fora

A base abstrata expõe estes hooks `internal`:

```solidity
function _mint(address to, uint256 amount) internal virtual;
function _burn(address from, uint256 amount) internal virtual;
function _addYieldProgram(uint64 start, uint64 end, uint128 ratePerSecond)
    internal virtual returns (uint256 id);
function _deactivateYieldProgram(uint256 id) internal virtual;
function _applySplit(uint256 numerator, uint256 denominator) internal virtual;
```

Você herda e decide quem pode chamar cada um. Olha como fica usando dois
papéis (owner + treasurer):

```solidity
import {ERC20YieldSplit} from "yield_stock_split/ERC20YieldSplit.sol";

contract MeuToken is ERC20YieldSplit {
    address public owner;
    address public treasurer;

    constructor(address o, address t) ERC20YieldSplit("Meu", "MEU") {
        owner = o;
        treasurer = t;
    }

    modifier onlyOwner() { require(msg.sender == owner); _; }
    modifier onlyTreasurer() { require(msg.sender == treasurer); _; }

    // Tesouraria emite e queima tokens
    function mint(address to, uint256 amt) external onlyTreasurer { _mint(to, amt); }
    function burn(address from, uint256 amt) external onlyTreasurer { _burn(from, amt); }

    // Owner controla a régua: yield e splits
    function applySplit(uint256 n, uint256 d) external onlyOwner { _applySplit(n, d); }
    function addProgram(uint64 s, uint64 e, uint128 r) external onlyOwner
        returns (uint256) { return _addYieldProgram(s, e, r); }
    function cancelProgram(uint256 id) external onlyOwner { _deactivateYieldProgram(id); }
}
```

Esse exemplo está em [`test/ERC20YieldSplit.t.sol`](./test/ERC20YieldSplit.t.sol)
(`contract DualRoleToken`) — totalmente testado.

Se você quiser o caminho fácil, use `YieldToken.sol` como está: gestor único
com um único endereço.

---

## A ideia central, em três linhas

```
balanceOf(user) = shares[user] * yieldIndex / 1e27
```

- `shares[user]` muda só em transferência / mint / burn.
- `yieldIndex` muda no tempo (yield) e em eventos (split). É um único
  storage global. Mexer nele é uma escrita.
- Saldo de qualquer holder é uma **leitura** que faz uma multiplicação.
  Yield já vem aplicado, mesmo que ninguém tenha tocado a conta da pessoa.

---

## O que a biblioteca te dá

### 1. Yield acumulável e com vencimento

```solidity
uint128 r = token.APYBpsToRate(500); // 5% APY linear
token.addYieldProgram(uint64(block.timestamp), uint64(block.timestamp + 365 days), r);
```

- `start` e `end` definem a janela. `end = 0` = perpétuo.
- Rodam **vários ao mesmo tempo**: as taxas **somam** dentro do trecho de
  sobreposição. Programa de 5% + programa de 3% durante 1 ano sobreposto =
  8% efetivo nesse 1 ano.
- Programas não podem ser retroativos (`start >= block.timestamp`).
- `deactivateYieldProgram(id)` corta um programa em andamento (yield
  passado fica preservado, futuro é zerado).

Casos cobertos por teste:

| Cenário | Teste |
|---|---|
| Programa único 10% por 1 ano | `test_singleProgramAccruesOverTime` |
| Programa com data de fim deixa saldo congelado | `test_programWithEndDateStops` |
| Cancelamento congela yield | `test_programDeactivationFreezesYield` |
| Dois programas 100% sobrepostos somam taxas | `test_overlappingProgramsCompose` |
| Sobreposição parcial: contrato segmenta corretamente | `test_partialOverlapPrograms` |
| Programas em sequência, taxas diferentes | `test_threeSequentialProgramsDifferentRates` |
| Programa começa no futuro | `test_programScheduledForFuture` |

### 2. Desdobramento / agrupamento — `applySplit`

```solidity
token.applySplit(2, 1); // 2-for-1: todo mundo dobra
token.applySplit(1, 2); // 1-for-2: todo mundo cai pela metade
token.applySplit(3, 2); // bônus de 50%
```

Custo: **O(1)**. Faz uma multiplicação no `yieldIndex`. Todo saldo é
reflexo disso na próxima leitura.

**Não tem cooldown.** O gestor pode dobrar hoje e reduzir pela metade
amanhã se quiser. Pode encadear três splits no mesmo bloco. Tudo testado:

- `test_splitDoublesAllBalances`
- `test_reverseSplitHalves`
- **`test_doubleTodayHalveTomorrow`** — exatamente o caso "dobra num dia, reduz no outro"
- **`test_threeSplitsInOneTransaction`** — três splits em sequência num bloco só
- `test_splitDoesNotInterruptRunningProgram` — split combina com yield ativo
- `test_splitAfterTwoYearsCombinesWithYield` — yield de 2 anos + split 2:1

### Por que isso é útil na vida real

- **Tokenização de cotas/imóveis/fundos**: NAV muda → `applySplit` reflete.
  Sem migração, sem snapshot.
- **Stablecoins com yield embutido** (estilo aDAI, stETH, sUSDe): rate por
  segundo é literalmente isso.
- **Fidelidade com bônus por temporada**: programa permanente de 2% +
  programa de Black Friday de +5% por 7 dias. Sobrepõem, somam, expiram
  sozinhos.
- **Vencimentos programados**: "yield termina em 31/dez" — coloca `end`
  no programa. Não precisa de keeper desligando.
- **Eventos discretos de mercado**: bonificação, ajuste por inflação
  mensal, redução por perda de pool — qualquer coisa que se modela como
  "multiplicador no índice" entra em `applySplit`.
- **Tokens de salário/vesting com revisão**: gestor adiciona um novo
  programa quando muda a regra. O passado fica intacto.

A flexibilidade de **dobrar em um dia e reduzir no outro** parece estranha
até você lembrar que isso *é* a operação que bolsas fazem o tempo todo
(desdobramento + grupamento), e que stablecoins algorítmicas precisam pra
defender peg, e que fundos tokenizados precisam pra refletir AUM. Em
contrato tradicional, cada uma dessas operações exigiria iterar holders ou
migrar token. Aqui, é uma transação.

---

## Streaming payments vs. rebase index — quando usar qual

Tem outra forma comum de "dar yield em token": **streaming payments**
(estilo Sablier / Superfluid). Cada holder tem um fluxo contínuo recebendo
`rate × balance × dt`, claim-on-pull ou push-lazy.

A fronteira de design entre streaming e rebase fica clara assim:

| Operação | Streaming payments | Rebase index (essa biblioteca) |
|---|---|---|
| Yield contínuo, taxa fixa | ✅ | ✅ |
| Yields acumuláveis com janelas diferentes | ✅ trivial (soma streams) | ✅ (`addYieldProgram`, taxas somam) |
| **Desdobramento (1 vira 2)** | ✅ via mint proporcional | ✅ via `applySplit(2,1)` O(1) |
| **Agrupamento (2 vira 1)** | ❌ exige migrar pra novo token | ✅ via `applySplit(1,2)` O(1) |
| Compatibilidade com wallets ingênuas | ✅ saldo "real" sempre certo | ⚠️ é rebase — alguns explorers calculam errado |
| Gas em N holders | O(1) escrita global; claim O(1) por holder | O(1) total, sem claim |
| Yield em outro ativo (ex: dividendo em USDC) | ✅ natural | precisa camada extra |

**Resumo prático**: streaming não consegue *agrupar* sem trocar o token,
porque os holders detêm tokens reais e o contrato não tem autoridade pra
queimar à força. Rebase resolve isso de graça porque o holder nunca
detém tokens "soltos" — detém shares, e a régua que converte share→saldo é
o que muda. É *exatamente* a mecânica de desdobramento de ação numa bolsa
de verdade.

O custo do rebase é a compatibilidade: alguns dApps/wallets antigas não
sabem que o saldo varia sem `Transfer` event. Wallets sérias (Etherscan,
MetaMask, Rabby) já entendem o padrão de stETH/aTokens, então na prática
isso só dói se você precisar listar em algum AMM antigo.

---

## Sobre snapshot

Pergunta clássica: *precisa snapshot? como lidar com snapshot com muitos
holders e limite de gas?*

**Pra dar yield em si: não precisa.** Yield é função do tempo e do índice.
Ninguém precisa congelar nada. O `ERC20Snapshot` da OpenZeppelin é caro
exatamente porque guarda histórico **por holder**, e isso é o que esse
design evita.

**Se você quiser saldo histórico (governança, dividendo de outro ativo):**
a base já guarda `_indexHistory[]` — checkpoints `(timestamp, índice)` toda
vez que o índice muda. Pra `balanceOfAt(user, t)` completo faltaria
checkpoint **das shares por usuário**, atualizado em transferência/mint/burn
(estilo `ERC20Votes` da OZ). Não coloquei pra manter a biblioteca leve, mas
é extensão direta. Custo: O(log n) por leitura, sem nunca iterar holders.

| Você quer… | Precisa snapshot? | O que fazer |
|---|---|---|
| Dar yield contínuo | Não | Programa de yield. |
| Programas com vencimento e acumuláveis | Não | `addYieldProgram` com `start`/`end`. |
| "Dobrar tokens" / "Reduzir pela metade" | Não | `applySplit`. |
| Saldo do user no bloco passado | Sim | Checkpoint **por usuário** sobre shares + `_indexHistory` (já tem). Busca O(log n). |
| Saber `totalSupply` num bloco passado | Sim, leve | Checkpoint do `_totalShares` em mint/burn. |

---

## Como o accrue funciona quando os programas se sobrepõem

Imagina dois programas:

- A: 10% a.a. de t=0 até t=2 anos
- B: 10% a.a. de t=1 ano até t=3 anos

Se você passa 3 anos sem chamar `accrue` e pede `balanceOf` no fim, o
contrato precisa saber:

- ano 1: só A vale → +10%
- ano 2: A e B valem → +20% (somando taxas)
- ano 3: só B vale → +10%

Pra fazer isso direito, `_currentIndex()` faz três coisas:

1. Coleta os **breakpoints** — todos os `start`/`end` de programas que caem
   dentro da janela `[lastAccrual, now]`.
2. Ordena os breakpoints (insertion sort; programas são poucos e
   controlados pelo gestor).
3. Pra cada sub-segmento entre breakpoints consecutivos, **soma** as taxas
   dos programas ativos naquele sub-segmento e aplica
   `idx *= (1 + soma * dt)`.

Resultado: 1000 → 1100 → 1320 → 1452 (testado em
`test_partialOverlapPrograms`).

Trade-off: a aplicação é **linear dentro de cada sub-segmento, composta
entre sub-segmentos**. Não é juros compostos contínuos puros (que dariam
~1.21 por ano com 20%, vs. nosso 1.20). O erro é fração de basis point em
janelas curtas e taxas razoáveis. Pra trocar pra composto contínuo de
verdade, precisa `rpow` (estilo MakerDAO) — fica mais caro em gas. Não
fiz porque na prática ninguém percebe a diferença.

---

## Como rodar

Pré-requisitos: [Foundry](https://book.getfoundry.sh/getting-started/installation).

```bash
git clone --recurse-submodules https://github.com/afa7789/yield_stock_split
cd yield_stock_split
forge build
forge test
forge test -vvv
forge test --match-test test_doubleTodayHalveTomorrow -vvv
```

Se você esqueceu o `--recurse-submodules`:

```bash
git submodule update --init --recursive
```

### Usar como dependência

Dentro do seu projeto Foundry:

```bash
forge install afa7789/yield_stock_split
```

E no seu contrato:

```solidity
import {ERC20YieldSplit} from "yield_stock_split/ERC20YieldSplit.sol";
```

### Deploy do exemplo concreto

```bash
forge create src/YieldToken.sol:YieldToken \
  --rpc-url $RPC_URL \
  --private-key $PRIVATE_KEY \
  --constructor-args "Yield" "YLD" 0xYourManagerAddress
```

---

## API resumida

### `ERC20YieldSplit` (abstrata)

```solidity
// ERC20 público
function totalSupply() public view virtual returns (uint256);
function balanceOf(address) public view virtual returns (uint256);
function transfer(address to, uint256 amount) external returns (bool);
function transferFrom(address from, address to, uint256 amount) external returns (bool);
function approve(address spender, uint256 amount) external returns (bool);

// Específico
function sharesOf(address) external view returns (uint256);
function currentIndex() external view returns (uint256);
function programsLength() external view returns (uint256);
function programs(uint256 id) external view returns (YieldProgram memory);
function indexHistoryLength() external view returns (uint256);
function indexHistory(uint256 i) external view returns (IndexPoint memory);
function APYBpsToRate(uint256 apyBps) public pure returns (uint128);
function accrue() external;

// Hooks internos pra subclasse expor com access control próprio
function _mint(address to, uint256 amount) internal virtual;
function _burn(address from, uint256 amount) internal virtual;
function _addYieldProgram(uint64 start, uint64 end, uint128 ratePerSecond)
    internal virtual returns (uint256 id);
function _deactivateYieldProgram(uint256 id) internal virtual;
function _applySplit(uint256 numerator, uint256 denominator) internal virtual;
```

### `YieldToken` (concreto, exemplo de access control)

Mesma superfície da base, mais:

```solidity
function manager() external view returns (address);
function setManager(address newManager) external; // onlyManager
function mint(address to, uint256 amount) external; // onlyManager
function burn(address from, uint256 amount) external; // onlyManager
function addYieldProgram(uint64 start, uint64 end, uint128 ratePerSecond)
    external returns (uint256); // onlyManager
function deactivateYieldProgram(uint256 id) external; // onlyManager
function applySplit(uint256 numerator, uint256 denominator) external; // onlyManager
```

---

## Trade-offs e o que ficou de fora

| Coisa | Status | Por quê |
|---|---|---|
| Juros lineares por sub-segmento | Implementado | Erro \<1 bp em rates típicas, gas barato. |
| Juros compostos contínuos (`rpow`) | Não tem | Trocar é uma função; só vale a pena com rates altíssimas. |
| `balanceOfAt(user, t)` | Tem `_indexHistory`, falta checkpoint de shares por user | Extensão direta no estilo `ERC20Votes`. |
| Eventos `Transfer` em accrue/split | Não emite | Em rebase, emitir um Transfer por holder não escala — é exatamente o que estamos evitando. Indexers de rebase leem o índice. |
| Multisig / DAO de gestores | Não tem (no exemplo concreto) | A base é agnóstica. O exemplo `YieldToken` usa um endereço único; herda e troca pra Ownable/AccessControl/Safe à vontade. |
| Permit (EIP-2612) | Não tem | Adição padrão se precisar approve gasless. |
| Pausabilidade | Não tem | Adição padrão se precisar. |
| Limite do número de programas | Não tem | O gestor controla. Em produção, recomendo cap (~50) pra manter `accrue` barato (é O(programas²) no pior caso). |

---

## Licença

MIT.
