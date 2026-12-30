# Upkeep

[English](README.md) | **Português (BR)**

Atualize tudo em um PC Windows a partir de uma única janela, e configure um PC
novo do zero.

Upkeep é um painel em Rust/egui que envolve um motor em batch que aciona o
[topgrade](https://github.com/topgrade-rs/topgrade), winget, Chocolatey,
Windows Update, a Microsoft Store, Steam e JDownloader. Também traz um
caminho para PC novo: ponto de restauração, ajustes, drivers e um catálogo de
apps com predefinições.

## Leia antes de rodar

**O Upkeep roda com privilégios de administrador.** A interface carrega um
manifesto `requireAdministrator` e o motor herda essa elevação, porque
instalar atualizações no sistema todo exige isso. Isso tem consequências que
vale entender:

- **Executa scripts de terceiros como administrador.** Os ajustes de PC novo
  e Otimizar usam o [winutil](https://github.com/ChrisTitusTech/winutil)
  fixado na versão em `vendor/winutil`, conferido pelo SHA-256 de `pin.json`
  antes de cada execução. Assim, uma versão nova do winutil não muda o que um
  ajuste faz até a versão fixada ser trocada (`vendor/winutil/Update-Winutil.ps1`, que
  também roda `tests/Winutil.Tests.ps1`). A ferramenta "Abrir winutil" ainda
  abre o `irm https://christitus.com/win | iex` atual. O Chocolatey é
  instalado a partir de `community.chocolatey.org/install.ps1`. É código
  remoto rodando como administrador, acionado por você, e você deve estar
  confortável com isso antes de usar esses recursos.
- **Instala automaticamente as ferramentas** de que depende: Chocolatey,
  topgrade e o módulo do PowerShell `PSWindowsUpdate`.
- **Os launchers de jogos são abertos sem privilégios de administrador**, por
  uma tarefa agendada. Se o Windows recusar essa tarefa, eles abrem como
  administrador durante a sessão, assim como os jogos abertos a partir deles;
  o log avisa.

## Monitor de atualizações (1.10.0)

Ative **Avisar quando houver atualizações** na página Atualizar ou no menu da
engrenagem. Um programa pequeno, `UpkeepMonitor.exe`, passa a abrir quando você
entra no Windows e mostra um ícone ao lado do relógio. A cada 6 horas ele
procura:

- atualizações de apps no winget, sem os apps fixados ou ignorados;
- atualizações do Windows encontradas na última busca do próprio Windows;
- uma versão nova do Upkeep no GitHub.

Ele mostra uma notificação para cada versão nova, e o ícone fica com um ponto
laranja enquanto houver atualizações pendentes. Roda sem privilégios de
administrador e nunca instala nada; clicar na notificação abre o Upkeep. Ele
não verifica durante uma atualização nem com a economia de bateria ligada.

Vem desligado. Para desligar de novo, use a mesma opção ou clique no ícone com
o botão direito. Para mudar o intervalo, altere `Hours` em
`%LOCALAPPDATA%\Upkeep\monitor.json`.

## Padrões que você pode querer mudar

- **Atualizações bloqueadas por um programa aberto terminam na próxima
  inicialização (1.10.0).** O Upkeep guarda o instalador em
  `Program Files\Upkeep\Pending`, confere o SHA-256 do winget, e a tarefa
  agendada `Upkeep Pending Installs` o executa como SYSTEM quando o Windows
  inicia. A tarefa se remove ao terminar. Para cancelar, exclua-a no Agendador
  de Tarefas. Só vale para apps instalados para todos os usuários.
- **Atualização completa por padrão (1.7.0).** Windows Update, Microsoft Store,
  Steam, ferramentas de desenvolvimento e outros atualizadores compatíveis já
  começam selecionados junto dos apps WinGet. Verifique os apps e use
  **Revisar e atualizar**. Os serviços detectam seus itens durante a execução;
  a prévia lista os pacotes WinGet. É possível desmarcar categorias. Pins, apps
  ignorados no WinGet e a proteção do EA continuam valendo. Outros gerenciadores
  podem atualizar apps desmarcados no WinGet. A confirmação tem uma única lista
  rolável e botões sempre visíveis.

- **A atualização para 26H2 faz parte de uma execução completa (1.8.0).** O
  Windows 11 26H2 vem como pacote de habilitação, então a etapa remove
  qualquer adiamento de atualização de recursos (aquele que o ajuste
  "somente segurança" do WinUtil deixa para trás, salvo para poder ser
  restaurado), instala a atualização cumulativa necessária e aplica a
  KB5121794 - pelo Windows Update quando a distribuição gradual já chegou
  nesta máquina, e pela CDN da Microsoft quando ainda não chegou. Só instala
  pacotes com assinatura válida da Microsoft. Exige reiniciar para concluir e
  nunca reinicia sozinho; o resumo mostra `ok - restart required`. Máquinas
  já no 26H2, ou em um build incompatível com o pacote, aparecem como
  `skipped`. Desmarque **Atualização de versão do Windows (26H2)** para não
  mexer na versão do Windows.
- **Clientes independentes rodam em paralelo (1.8.0).** Loja, JDownloader e
  Steam rodam em até três workers ocultos, iniciados *antes* dos
  gerenciadores de pacotes em vez de depois, e aguardados antes do resumo.
  Nenhum deles chama winget, choco ou msiexec, então não há disputa entre
  instaladores, e os downloads de jogos da Steam deixam de somar tempo ao
  total. Cada worker tem um tempo limite; resultados e saída ficam no log da
  execução. Os gerenciadores de pacotes continuam sequenciais entre si, e a
  manutenção do Windows continua rodando sozinha.
- **Etapas com falha agora aparecem como falha.** Erros do topgrade e
  atualizações do winget não resolvidas aparecem como erros no resumo e fazem
  o motor sair com código diferente de zero.
- **Apps que o winget não consegue atualizar aparecem listados, não como
  erro (1.8.2).** Uma instalação por usuário cujo manifesto só oferece
  instalação para a máquina, um instalador que mudou de tipo (Sunshine, de
  NSIS para WiX) ou um app que se atualiza sozinho aparecem antes do resumo
  em "Needs a manual update", com o motivo e o comando para resolver. A linha
  do winget passa a mostrar `ok - some apps need a manual update`. O Upkeep
  também resolve sozinho os casos comuns: fecha o Epic antes do MSI dele
  rodar, atualiza instalações Inno por usuário, como o Zed, com o próprio
  instalador, deixa o Edge para o EdgeUpdate e segura o Git for Windows na
  execução enquanto o Git Bash ou outro programa da pasta dele estiver aberto.
- **Claude Code e Codex CLI (1.8.2).** Atualizados pelo mesmo canal que os
  instalou: pacotes globais do npm com `npm install -g`, o instalador nativo
  do Claude Code e o instalador avulso do Codex com o próprio comando
  `update`. Instalações por winget, Chocolatey, Scoop e Loja ficam com essas
  etapas. A etapa de Claude Code do próprio topgrade fica desligada, para
  não atualizar duas vezes (1.8.3).
- **Menos erros falsos (1.8.3).** Uma passada do Windows Update que falha é
  repetida uma vez, e a linha só mostra `error` se a repetição também
  falhar. Quando o Windows Update não oferece a atualização cumulativa que
  o 26H2 exige antes, a etapa do 26H2 a lista em "Needs a manual update" em
  vez de pedir uma reinicialização que não resolveria. Uma atualização do
  App Installer que informa sucesso não é instalada uma segunda vez.
- **Programas em uso não fazem mais a execução falhar (1.8.4).** Enquanto
  houver processos `uv run` ou `uvx` abertos, a etapa de uv do topgrade fica
  de fora naquela execução e `uv tool upgrade --all` roda diretamente; só a
  limpeza do cache do uv fica para outra vez. O Git for Windows é segurado no
  winget, além do Chocolatey, enquanto o Git Bash ou outro programa da pasta
  dele estiver aberto. Apps cujo instalador informa sucesso enquanto o
  Windows continua mostrando a versão antiga, e apps da Loja que estão
  abertos (`0x80073D02`), vão para "Needs a manual update" em vez de deixar a
  linha vermelha.
- **As atualizações da Loja são conferidas pela versão instalada (1.8.5).**
  A etapa da Loja espera todos os apps da fila juntos, por até 10 minutos, e
  para antes se nada mudar por 3 minutos. Um app só conta como atualizado se
  a versão instalada mudou; os outros aparecem como abertos, cancelados pela
  própria Loja ou ainda na fila. Um instalador do winget que informou sucesso
  sem mudar a versão (Logitech G HUB) não roda de novo até o winget oferecer
  uma versão mais nova.
- **Escolha como o Claude Code e o Codex CLI são instalados (1.8.6).** A
  verificação de atualizações encontra cada instalação (npm, o instalador
  próprio da ferramenta, WinGet) e a versão que cada método oferece; o
  Claude Code do WinGet pode ficar várias versões atrás do npm. Em Confirmar
  atualizações há a opção "Atualizar por" para cada ferramenta, salva no
  `settings.json` em `AiCliChannels`. Uma troca instala pelo novo método,
  confere, e só então remove a instalação antiga. (A 1.8.6 saiu com esta
  etapa falhando em toda execução; corrigido na 1.8.7.)
- **O Battle.net fica com o próprio atualizador (1.8.7).** O winget não
  consegue atualizá-lo sem um local de instalação, então a etapa do winget o
  pula; o Battle.net se atualiza quando o Upkeep o abre depois das
  atualizações.
- **Skills do Claude Code, G HUB e driver NVIDIA (1.8.8).** As skills em
  `~\.claude\skills` são atualizadas de onde vieram: GitHub via
  `gh skill`, qualquer repositório git (liste os seus em `AgentSkillRepos`;
  repositórios privados no Gitea usam `GITEA_TOKEN`) ou o instalador do
  graphify. Skills editadas ficam como estão, e cada cópia substituída
  ganha um backup antes. Em Confirmar atualizações dá para manter qualquer
  skill como está. O atualizador do G HUB roda mesmo com o serviço
  desativado, que volta ao estado anterior depois. Um driver NVIDIA mais
  novo aparece no fim da execução com o botão "Abrir NVCleanstall". (A 1.8.8
  não foi publicada; isto sai na 1.8.9.)
- **Execuções mais rápidas, e por SSH (1.8.9).** O winget instala os pacotes
  cujo instalador não usa o Windows Installer numa segunda fila, junto com os
  demais, e os atualizadores de linguagens e ferramentas do topgrade rodam
  durante o winget. Iniciado por SSH, o motor roda na sessão de desktop
  conectada (o winget não abre numa sessão SSH) e devolve a saída.
- **Downloads antecipados (1.9.0).** Todos os pacotes pendentes do winget
  baixam de uma vez, quatro por vez, no cache do próprio winget, e cada um
  instala assim que o download termina. Se o Windows PowerShell não abrir
  para o seu usuário normal (um drive de rede travado faz isso), as
  atualizações como usuário normal são puladas após uma checagem de 20
  segundos, em vez de travar a execução.
- **Drives de rede travados não seguram a execução (1.9.2).** Quando o
  Windows PowerShell não abre para o seu usuário normal, as skills do Claude
  Code e as CLIs de IA atualizam pelo próprio processo do motor, com a mesma
  conta. Via SSH, a passagem para a sessão da área de trabalho não abre mais o
  Windows PowerShell na sessão SSH, então começa em um segundo em vez de
  esperar pelos drives.
- **Sem espera por download travado; RustDesk atualiza (1.9.3).** Um
  download que o winget começa antes e que nunca termina é parado após 5
  minutos, e o winget baixa esse pacote durante a instalação. O fim da etapa do
  winget não espera mais por ele. O RustDesk, que não tem pacote no winget,
  atualiza pela versão assinada no GitHub. A barra de progresso segue o tempo
  das suas execuções anteriores e mostra o tempo restante.
- **A lista do winget é lida certo; skills têm um dono só (1.9.4).** Uma
  tabela em que dois rótulos de coluna ficam a um espaço de distância não é
  mais lida como nada pendente. Skills que o CLI `skills` acompanha ficam com
  a etapa Skills do topgrade, e arquivos da pasta de skills que a sua conta
  não consegue abrir têm o acesso devolvido.
- **Itens de inicialização ficam como você deixou (1.9.5).** A aba Tarefas
  agendadas lista a tarefa de cada app e quando ela roda. Inicialização e
  Tarefas agendadas têm um botão que desliga tudo o que pode ser desligado. O
  que você desliga ali é desligado de novo depois de atualizações de apps que
  o religam.
- **O atualizador do G HUB fica em Manual (1.9.6).** Inicialização e Serviços
  não lista mais o serviço de atualização do Logitech G HUB como algo que pode
  ser desligado. O G HUB o inicia ao abrir e falha quando ele está desativado.
- **O PowerShell 7.7 se instala sozinho (1.9.7).** O winget só distribui o 7.7
  como pacote MSIX, e não consegue atualizar uma instalação MSI do 7.6 para
  ele. O Upkeep instala o MSIX e depois remove o MSI. Um download que o
  servidor do fabricante recusa (403 ou 404) vai para a lista de atualização
  manual em vez de dar erro no winget.
- **Execuções mais curtas, e uma versão sem direitos de administrador
  (1.9.8).** O Chocolatey não reinstala mais um app que o winget acabou de
  atualizar, e os passos rápidos do topgrade agora rodam junto com o winget
  também quando iniciados pelo painel. O `Upkeep-NoAdmin.zip` nunca mostra o
  aviso do UAC. Ele atualiza os apps instalados para a sua conta, a Store, a
  Steam e suas ferramentas de desenvolvimento, e pula o Windows Update, o
  Chocolatey e os apps instalados para todos os usuários.
- **Um painel mais calmo, 262 apps (1.9.9).** Uma só barra no topo, verde só
  no botão principal, pesquisa em Instalar Apps, interruptores em Inicialização
  e Serviços, e o tema Sistema segue o modo escuro do Windows. A opção 26H2 some
  num PC que já está nela. O Chocolatey e o topgrade deixam em paz todo app que
  o winget acompanha, e o winget é encontrado mesmo quando a pasta dele falta no
  PATH.
- **Execuções mais curtas (1.9.14).** Atualizações que não afetam umas às outras
  agora rodam ao mesmo tempo. Uma execução sem nada para instalar levou 1 min 31 s
  em um PC com Windows 11. Uma skill barrada pela auditoria de segurança não impede
  mais a atualização das outras, e um app da Store preso pelo próprio serviço em
  segundo plano consegue atualizar.
- **Menos erros falsos (1.9.13).** Funciona com o topgrade 18. O RustDesk volta a atualizar depois do novo
  certificado dele, uma consulta ao GitHub que nunca responde não segura mais a
  execução, e uma atualização barrada pelo fornecedor ou por um programa em uso
  aparece como atualização manual, com o motivo, em vez de falhar o winget.
- **Atualização do Upkeep com um clique, driver NVIDIA (1.9.12).** "Atualizar
  agora" baixa o novo Upkeep, confere o SHA-256, instala e abre de novo. O PC
  novo instala o driver NVIDIA mais recente sem o NVIDIA App (dá para
  desmarcar), e a página Atualizar também oferece isso. O Otimizar não roda
  mais uma atualização.
- **Correções no PC novo (1.9.11).** Desligar o Smart App Control não para mais
  a configuração, e um app que falha porque há uma reinicialização pendente é
  instalado depois dela.
- **O PC novo atualiza tudo (1.9.10).** A configuração termina com uma
  atualização completa e liga mais coisas por padrão, como modo escuro, menos
  telemetria e menos apps pré-instalados. Cada uma pode ser desmarcada. A
  versão sem direitos de administrador agora funciona num PC novo, e uma
  atualização que para antes do fim não informa mais sucesso.

- **Pins: vale a pena ler este item.** Um pacote fixado ("pin") deixa de
  receber atualizações, *inclusive atualizações de segurança*. Quatro
  pacotes já vêm fixados, por dois motivos diferentes:
  - **Adobe Acrobat Reader** (`.64-bit`, `.32-bit`, `Acrobat.Pro`, e os
    equivalentes no Chocolatey) está fixado **por preferência do autor**,
    sem motivo técnico. O Acrobat é um alvo frequente de vulnerabilidades
    exploradas, então manter esse pin significa rodar um leitor de PDF
    conhecidamente desatualizado. **Se você não é o autor, provavelmente vai
    querer remover esse pin**, seja pela aba Pins ou com:
    ```
    winget pin remove --id Adobe.Acrobat.Reader.64-bit
    choco  pin remove -n=adobereader
    ```
  - **MiKTeX** e **Heroic** estão fixados porque os próprios atualizadores
    deles são quebrados; fixar evita uma falha garantida a cada execução e
    não custa nada.
- `apps.json` e `presets/` são um catálogo curado, não uma recomendação.
  Leia-os antes de rodar o caminho de PC novo.

## Em um PC recém-instalado

O caminho de PC novo foi feito para seguir em frente quando uma instalação
nova do Windows ainda está pela metade, em vez de travar na primeira coisa
que falta:

- **Não precisa do Visual C++ Redistributable.** O runtime C está embutido no
  `Upkeep.exe`.
- **Não precisa de driver de vídeo.** Sem OpenGL 2.0 (por exemplo, ainda no
  "Adaptador de Vídeo Básico da Microsoft") a interface troca de OpenGL para
  DirectX 12, que também roda no renderizador por software do Windows.
  Qualquer outra falha ao abrir mostra uma caixa de erro, em vez de a janela
  simplesmente nunca aparecer.
- **Controle Inteligente de Aplicativos (Smart App Control).** Numa
  instalação nova do Windows 11 ele começa em modo de avaliação e pode se
  ligar sozinho; ligado, bloqueia instaladores, drivers e DLLs sem assinatura
  ou recém-lançados. O Git, por exemplo, pode falhar com **Imagem Incorreta**
  em `zlib1.dll` e o código `0xc0e90002`. A configuração informa o estado a
  cada execução e lista os arquivos bloqueados durante ela (evento 3077 do
  CodeIntegrity, política `VerifiedAndReputableDesktop`). Marque **Desligar o
  Controle Inteligente de Aplicativos** na página PC novo (ou use
  `-DisableSmartAppControl`) para desligá-lo antes de instalar drivers e
  apps; o estado anterior fica salvo no relatório. Se o Windows continuar
  aplicando o bloqueio até reiniciar, a configuração avisa e oferece a
  reinicialização. Isso reduz a proteção do PC inteiro: versões recentes do
  Windows 11 permitem religar em **Segurança do Windows > Controle de
  aplicativos e do navegador**; as antigas, só reinstalando. Num PC
  gerenciado, peça ao administrador.
- **O Windows bloqueia o instalador.** Com o Controle Inteligente de
  Aplicativos ligado, o `Upkeep-Setup.exe` pode falhar com a mensagem de que
  uma política de Controle de Aplicativos bloqueou o arquivo, porque o Upkeep
  não é assinado. Baixe o `Upkeep-Portable.zip`, extraia e abra o
  `Upkeep.exe`. Num teste no Windows 11 build 26300, o instalador foi
  bloqueado e a versão portátil abriu. O Windows decide pela reputação de
  cada arquivo, então pode bloquear também a versão portátil. Nesse caso, é
  preciso desligar o Controle Inteligente de Aplicativos em **Segurança do
  Windows > Controle de aplicativos e do navegador** para abrir o Upkeep.
- **Reinicialização pendente (Windows Update).** Os poucos ajustes do winutil
  que passam pelo serviço de manutenção do Windows (remoção do Recall,
  limpeza de componentes, armazenamento reservado, recursos opcionais) ficam
  pendentes. Uma pergunta permite reiniciar agora, continuar após reiniciar
  depois, ou cancelar. Só a continuação aprovada roda após reiniciar e entrar.
  Instaladores que ativam recursos do Windows (Docker Desktop, WSL e
  distribuições WSL) são pulados com um aviso até você reiniciar.
- **Nada espera para sempre.** O winutil (`WinutilTimeoutMin`, padrão 20),
  cada instalação de app (`AppInstallTimeoutMin`, 30) e o SDIO
  (`SDIOTimeoutMin`, 45) têm limite de tempo; um processo travado é encerrado
  junto com seus filhos e a execução continua.
- **Servidor de download do SDIO inacessível** (acontece em algumas redes
  brasileiras): o SDIO é pulado quando precisaria baixar algo e o servidor
  não responde; o Windows Update e o atualizador do fabricante continuam
  fornecendo drivers.
- **Driver Intel Thunderbolt em controladoras USB4.** O SDIO instala o driver
  Thunderbolt avulso da Intel em controladoras feitas para o driver USB4
  nativo do Windows, o que desativa a porta. A configuração agora deixa a
  troca de drivers desmarcada e não aplica o reparo específico desta máquina
  automaticamente. O script de reparo continua disponível separadamente.
- **WinGet ausente:** tenta registrar o App Installer e usar o módulo oficial
  de reparo. Prepara Chocolatey independentemente como alternativa. As falhas
  ficam registradas por app.
- **Prévia, repetição de falhas e backups:** veja as
  [notas da versão 1.5.0](docs/RELEASE-1.5.0.md).
  [A 1.5.1 adiciona a continuação opcional após reiniciar](docs/RELEASE-1.5.1.md),
  incluindo a preparação do WSL antes de instalar o Docker. Os relatórios,
  incluindo a lista de apps que precisam de atualização manual, ficam em
  `%LOCALAPPDATA%\Upkeep\Reports`, com instruções para cada falha.

## Opcional: tempos de inicialização

A página de Inicialização pode mostrar quanto tempo cada item de startup
leva. Esse dado não é distribuído com o programa: seriam os números de uma
máquina específica apresentados como se fossem os seus, então a coluna
Tempo fica em branco até você fornecer um `boot-times.json` ao lado do
executável:

```json
{
  "_comment": "segundos por item de inicialização; comparado sem diferenciar maiúsculas/minúsculas pelo nome",
  "some background service": 4.7,
  "another autostart app": 1.1
}
```

As chaves são os nomes (de item ou de exibição) em minúsculas; sufixos por
usuário como `_223a20` são removidos antes da busca. Um arquivo ausente ou
malformado é simplesmente ignorado.

## Compilando

Requer um toolchain Rust (MSVC) e, para o instalador, o Inno Setup 6.

```powershell
cd gui
cargo build --release          # gera gui\target\release\Upkeep.exe
cargo test --release           # testes da interface e do motor
cd ..
Invoke-Pester -Path .\tests    # testes das etapas em PowerShell (Pester 5.7.1, Windows PowerShell 5.1)

.\Build-Portable.ps1           # dist\Upkeep-Portable.zip + dist\Upkeep\
.\Build-Portable.ps1 -NoAdmin  # dist\Upkeep-NoAdmin.zip, sem pedir administrador
.\Build-Installer.ps1          # dist\Upkeep-Setup.exe
```

O executável localiza seus recursos subindo a partir do próprio diretório em
busca de `SystemUpdate_Topgrade.bat`, então a pasta portátil funciona a
partir de qualquer lugar.

## Estrutura

| Caminho | O que é |
| --- | --- |
| `gui/` | painel em Rust/egui (lib `dashboard_core` + binário `Upkeep`) |
| `SystemUpdate_Topgrade.bat` | o motor de atualização; roda também sozinho |
| `steps/` | as etapas do motor: winget, topgrade, Windows Update e a atualização para 26H2, Loja, Steam, JDownloader, CLIs de IA, launchers, a lista de atualizações manuais |
| `tests/` | testes Pester das etapas e do caminho de PC novo |
| `Setup-NewPC.ps1` | configuração de PC novo em uma única execução |
| `Repair-Usb4Driver.ps1` | remove um driver Intel Thunderbolt errado de controladoras USB4 |
| `Install-Apps.ps1`, `apps.json`, `presets/` | catálogo e instalador de apps |
| `installer/` | script do Inno Setup |
| `UpdateDashboard.ps1`, `Functions.ps1` | painel WPF legado, substituído |

## Status

Projeto pessoal, compartilhado caso seja útil. É desenvolvido tendo como
referência uma única máquina com Windows 11, então caminhos e suposições
podem precisar de ajuste em outras máquinas. Sem garantias. Veja
[LICENSE](LICENSE).
