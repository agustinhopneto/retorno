<p align="center"><img src="Packaging/icon-1024.png" width="160" alt="Ícone do Retorno"></p>

# Retorno

App de barra de menu para macOS que toca uma entrada de áudio (microfone, interface USB, placa de captura, etc.) na saída que você escolher, com latência de poucos milissegundos.

- Escolha da entrada e da saída (ou o padrão do sistema)
- Escolha de canais em interfaces com mais de um canal: estéreo 1/2, mix mono ou um canal só
- Volume com mudo, medidor de nível e indicador de saturação
- Tamanho do buffer (16 a 512 amostras) e latência estimada
- Aviso de microfonia quando o microfone e os alto-falantes do Mac estão em uso ao mesmo tempo
- Lembra as escolhas e volta a monitorar se estava ligado ao fechar; opção de abrir ao iniciar sessão

Requer macOS 15 ou mais novo. Funciona em Macs com Apple Silicon e Intel.

## Instalar

1. Baixe o `Retorno-<versão>.dmg` na página de [Releases](../../releases/latest).
2. Abra o DMG e arraste o Retorno para Aplicativos.
3. O app não é notarizado pela Apple, então o macOS bloqueia a primeira abertura. Tente abrir uma vez, depois vá em **Ajustes do Sistema › Privacidade e Segurança** e clique em **Abrir Mesmo Assim**. Outra opção é rodar no Terminal:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Retorno.app
   ```

4. Clique no ícone de orelha na barra de menu, ligue o monitoramento e permita o acesso ao microfone.

Use fones de ouvido: com o microfone e os alto-falantes do Mac ao mesmo tempo, dá microfonia.

## Compilar

```bash
./Scripts/build-app.sh                      # cria dist/Retorno.app
./Scripts/build-app.sh --install            # também copia para /Applications e abre
./Scripts/build-app.sh 1.0.0 --release      # também cria o DMG e o ZIP em dist/
```

O script assina com o certificado em `$SIGN_IDENTITY` ou no arquivo `.signing-identity` (fora do git). Sem eles, usa o primeiro certificado "Developer ID Application" ou "Apple Development" do Keychain, e por último assinatura ad-hoc. Com um certificado Developer ID, defina `NOTARY_PROFILE` (um perfil criado com `xcrun notarytool store-credentials`) para notarizar.

O ícone é desenhado por código: `swift Scripts/make-icon.swift Packaging/icon-1024.png`.

## Como funciona

O áudio passa direto pelo Core Audio: uma unidade AUHAL lê a entrada, um ring buffer sem locks guarda as amostras, e outra AUHAL toca na saída e converte a taxa de amostragem quando precisa. Assim a entrada e a saída podem ser dispositivos diferentes.

- `Sources/Retorno/MonitorEngine.swift`: as duas AUHAL, a seleção de canais e o volume
- `Sources/Retorno/RingBuffer.swift`: o buffer entre a entrada e a saída
- `Sources/Retorno/AudioDevices.swift`: lista de dispositivos e propriedades do Core Audio
- `Sources/Retorno/MonitorController.swift`: estado do app, preferências e reação a dispositivos conectados ou desconectados
- `Sources/Retorno/MonitorView.swift`: a janela da barra de menu
