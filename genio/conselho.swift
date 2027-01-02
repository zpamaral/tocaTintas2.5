// O conselho: os três modelos da Joana, cada um no que faz melhor, a vigiarem-se uns
// aos outros (desenho do ZP, 2027-01-01). O da Apple tria e diz se se respondeu ao que
// foi perguntado; o Gemma lê, pensa e vê se o sentido se manteve; o AMALIA fala, e dá
// pelo que é banal. Quem discorda devolve o trabalho e diz porquê. Este ficheiro só
// leva os recados e conta as voltas: interpretar é com eles.
//
// Medido a 2027-01-01. Espécie da fala: Apple 20 em 24, Gemma 22, erram em falas diferentes.
// (o AMALIA 3). Espécie de uma passagem: Gemma 7 em 7, Apple e AMALIA 2. Se a resposta
// responde ao que se perguntou: Gemma e AMALIA 11 em 14, Apple 10, e a maioria dos três 12.
// Se um texto de 1903 confirma um facto: Gemma e AMALIA 12 em 14.

import Foundation
import SQLite3
import FoundationModels

enum Especie: String, CaseIterable {
    case cumprimento, pergunta, ensina, corrige, queixa, musica, fonte
    var querDizer: String {
        switch self {
        case .cumprimento: "é uma saudação, um agradecimento ou uma despedida"
        case .pergunta: "quer saber, ou que lhe expliquem, listem ou contem, alguma coisa"
        case .ensina: "afirma ou explica um facto, ou dá uma opinião"
        case .corrige: "diz que ela trocou uma coisa por outra, e qual era a certa"
        case .queixa: "protesta que já lho tinha dito ou ensinado antes, ou que ela não lhe respondeu"
        case .musica: "quer ouvir música, ou uma lista de músicas para tocar"
        case .fonte: "quer saber onde é que ela leu, ou foi buscar, o que disse"
        }
    }
}
struct Objeccao { var frase: String?; var porque: String; var grave: Bool; var emenda: String? }   // a emenda: a mesma frase, sem o que ficou por confirmar
struct Triagem { var especie: Especie, inteira: String, licao = "" }   // a lição que venha dentro de uma pergunta

@Generable enum EspecieDita: String { case cumprimento, pergunta, ensina, corrige, queixa, musica, fonte }
@Generable struct FalaTriada {
    @Guide(description: "pergunta: quer saber alguma coisa. ensina: afirma ou explica um facto ou uma opinião. corrige: diz que a Joana trocou uma coisa por outra. queixa: protesta que já lho tinha dito ou que ela não respondeu. musica: quer ouvir ou uma lista para tocar. fonte: quer saber onde é que ela leu o que disse. cumprimento: saudação, agradecimento ou despedida.") var especie: EspecieDita
}
@Generable struct Parecer {
    @Guide(description: "true se a resposta trata do que foi perguntado, mesmo que diga que não sabe; false se fala de outra coisa ou foge à pergunta") var responde: Bool
}

// Com «sim» ou «não», o da Apple deixava passar uma mentira em cada três. Com estas três casas
// apanhou as 24 em 24 e só confirmou metade das verdades: o «confirma» dele vale, o resto não diz nada (2027-01-02).
@Generable enum Veredicto { case confirma, confirmaMasComOutraPessoaOuOutraData, negaOuNaoFalaDisso }
@Generable struct Conferencia { @Guide(description: "o que o texto faz à afirmação") var veredicto: Veredicto }
@Generable struct Ajuda { @Guide(description: "de 0 (não ajuda a responder) a 10 (responde directamente)", .range(0...10)) var nota: Int }

extension Falante {
    // O modelo da Apple, com a resposta presa a um formato. nil se faltar ou se se recusar
    // (recusou a barba da Barbuda): aí decidem os outros.
    func tronco<T: Generable>(_ pedido: String, _ sistema: String, _ tipo: T.Type) async -> T? {
        guard SystemLanguageModel.default.isAvailable else { return nil }
        return try? await LanguageModelSession(model: SystemLanguageModel(guardrails: .permissiveContentTransformations), instructions: sistema).respond(to: pedido, generating: tipo, options: GenerationOptions(sampling: .greedy)).content
    }
    func confirmaApple(_ facto: String, _ texto: String) async -> Bool {
        await tronco("Texto: «\(texto)»\n\nAfirmação: «\(facto)»", "Verificas afirmações contra um texto. Repara em quem fez o quê.", Conferencia.self)?.veredicto == .confirma
    }
    // O Gemma, sobre o que já leu para pensar: as notas e as leituras não se lêem outra vez.
    func noLido(_ pergunta: String) -> Double? {
        guard let l = jaLido, let e = encefalo else { return nil }
        let v = e.impressao(a: l.dropLast() + [l.last! + "]\n\nAgora não lhe respondas. Confere só uma coisa, pelas notas e pelo que leste.\n" + pergunta + " Responde apenas com «Sim» ou «Não»."], sistema: Cerebro.quemE)
        return v.isFinite ? v : 0
    }
    func peso(_ pergunta: String) -> Double {
        guard let v = encefalo?.impressao(de: pergunta, sistema: "Responde apenas com «Sim» ou «Não»."), v.isFinite else { return 0 }
        return v
    }
}

extension Cerebro {
    // MARK: A triagem

    // A Apple diz de que espécie é a fala; o Gemma também, e escreve-a por extenso, para
    // se perceber sem a conversa. Se discordarem, o Gemma pesa as duas hipóteses.
    func triar(_ frase: String, antes: [String]) async -> Triagem {
        let conversa = (fio.isEmpty ? "" : "Falavam de \(fio).\n") + antes.suffix(4).enumerated().map { ((antes.suffix(4).count - $0.offset) % 2 == 0 ? "ZP: " : "Joana: ") + $0.element.prefix(500) }.joined(separator: "\n")
        let pedido = (antes.isEmpty && fio.isEmpty ? "" : "Antes:\n\(conversa)\n\n") + "Última fala do ZP: «\(frase.prefix(1500))»"
        let daApple = await fala.tronco(pedido, "Ajudas a Joana, que conversa com o ZP sobre fado e jazz em português de Portugal. Classificas a última fala do ZP. Não respondes ao que ele diz.", FalaTriada.self).flatMap { Especie(rawValue: $0.especie.rawValue) }
        let sistema = """
            Ajudas a Joana, que conversa com o ZP sobre fado e jazz em português de Portugal. Recebes o que se disse antes e a última fala do ZP. Não lhe respondas. Escreve exactamente duas linhas, sem mais nada:
            ESPÉCIE: uma destas palavras: \(Especie.allCases.map(\.rawValue).joined(separator: ", "))
            FRASE: a última fala do ZP, na boca dele («eu» é o ZP, «tu» é a Joana), a perceber-se sem a conversa: troca «ele», «ela», «sua», «isso» e o que ficou por dizer pelos nomes completos de quem ou do que se falava antes. Se já se percebe sozinha, copia-a.

            \(Especie.allCases.map { "\($0.rawValue): \($0.querDizer)." }.joined(separator: " "))
            """
        let r = await fala.responder([pedido], sistema, temperatura: 0, maximo: 220, aParte: true) ?? ""
        let linhas = r.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let doGemma = linhas.first.flatMap { l in Especie.allCases.first { palavras(l).split(separator: " ").contains(Substring($0.rawValue)) } }
        var inteira = frase
        if let l = linhas.dropFirst().first, frase.count < 400 {
            let x = l.replacingOccurrences(of: "^FRASE\\s*:\\s*", with: "", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "«» "))
            if x.count > 3, x.count < 3 * frase.count + 120 { inteira = x }
        }
        var especie = doGemma ?? daApple ?? (frase.contains("?") ? .pergunta : .ensina)
        if let a = daApple, let g = doGemma, a != g {
            func p(_ e: Especie) -> Double { fala.peso(pedido + "\n\nCom esta última fala, o ZP \(e.querDizer)?") }
            especie = a == .fonte || g == .fonte ? .fonte : p(a) > p(g) ? a : g   // «onde leste isso?» não se confunde com mais nada
        }
        if especie == .queixa || especie == .corrige || especie == .fonte, antes.isEmpty { especie = frase.contains("?") ? .pergunta : .ensina }
        // Numa fala de várias frases, umas podem ensinar e outras pedir («por caso bicudo, eu entendo… Dá um exemplo»).
        var licao = ""
        let fs = Self.frases(frase)
        if [.pergunta, .ensina].contains(especie), daApple == .ensina || doGemma == .ensina, (2...4).contains(fs.count) {
            let ditas = fs.filter { !$0.hasSuffix("?") && fala.peso("O ZP disse: «\($0)»\n\nCom isto, explica ou afirma alguma coisa, em vez de perguntar ou de pedir?") > 0 }
            if !ditas.isEmpty, ditas.count < fs.count { licao = ditas.joined(separator: " "); especie = .pergunta; prova("LIÇÃO: \(licao)") }
        }
        prova("TRIAGEM: \(especie.rawValue) (Apple \(daApple?.rawValue ?? "—"), Gemma \(doGemma?.rawValue ?? "—")) | \(inteira)")
        return Triagem(especie: especie, inteira: inteira, licao: licao)
    }
    func prova(_ t: String) { if getenv("ZP_PROVA") != nil { aviso(String(format: "%.0f s  ", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 10000)) + t) } }

    // MARK: A leitura

    // Procura e lê. Se nenhuma passagem responder em cheio, pergunta-se o que falta e procura outra vez.
    // Primeiro os livros; a Wikipédia vem quando eles não chegam. De que ano é um disco, sabe-o ela logo.
    func investigar(_ pergunta: String, _ nomes: [String], gente: [String]) async -> [String] {
        let deDiscos = Self.perguntaPorDiscos(pergunta)
        let artista = mencoes(pergunta).artistas.first?.0
        let antes = deDiscos || artista != nil ? await daWikipedia(pergunta) : (certo: false, lido: [])
        if antes.certo { return antes.lido }
        // Se os livros nem lhe trazem o nome, não se gasta tempo a folheá-los.
        if let artista, antes.lido.count > 1, gente.isEmpty {
            var n = 0
            memoria.faz("SELECT COUNT(*) FROM passagens WHERE passagens MATCH ?", ["\"\(palavras(Self.forma(artista)))\""]) { n = Int(sqlite3_column_int($0, 0)) }
            if n == 0 { return antes.lido }
        }
        let l = await investigarLivros(pergunta, nomes, gente: gente)
        // De datas, ouvem-se as duas partes: um livro da estante dá a Amália nascida em 1923, e a Wikipédia em 1920 (2027-01-02).
        let deDatas = pergunta.range(of: "\\b(ano|anos|data|datas|quando|idade|nasc\\p{L}*|morr\\p{L}*|fale[cs]\\p{L}*)\\b", options: [.regularExpression, .caseInsensitive]) != nil
        if melhorUtilidade >= 3, !deDatas || !antes.lido.isEmpty { return Array((l + antes.lido).prefix(8)) }
        let w = deDiscos || artista != nil ? antes.lido : await daWikipedia(pergunta).lido
        return Array((l.prefix(w.isEmpty ? 7 : 4) + w).prefix(8))
    }
    func investigarLivros(_ pergunta: String, _ nomes: [String], gente: [String]) async -> [String] {
        let lido = await lidoSobre(pergunta, nomes, gente: gente)
        if fala.encefalo == nil || melhorUtilidade >= 3 || lido.isEmpty && nomes.isEmpty && gente.isEmpty { return lido }
        let r = await fala.responder(["Pergunta: «\(pergunta)»\n\nO que já encontrei:\n" + (lido.isEmpty ? "nada" : lido.map { String($0.prefix(350)) }.joined(separator: "\n- "))], """
            Estás a estudar, em livros sobre fado e jazz, para responder a uma pergunta. Se o que já encontraste chega para responder, escreve só: CHEGA. \
            Se falta o essencial, escreve PROCURAR: e de três a seis palavras ou nomes que devam vir na página que responde, diferentes dos que já trouxeram isto.
            """, temperatura: 0, maximo: 50, aParte: true) ?? ""
        prova("CHEGA? \(r)")
        guard let m = r.firstMatch(of: #/PROCURAR:?\s*(.+)/#) else { return lido }
        let antes = lidas, mais = await lidoSobre(pergunta, nomes, gente: gente, tambem: String(m.1)).filter { !lido.contains($0) }
        lidas += antes
        return Array((mais + lido).prefix(7))
    }

    // MARK: A vigilância

    // O que os três apontam a uma ideia. As graves são as que a tornam falsa.
    func objeccoes(_ r: String, a t: Triagem, contexto: String, notas: String, factos: [String], lido: [String]) async -> [Objeccao] {
        var o: [Objeccao] = []
        for f in duvidosas(r, contexto) {
            // Se está na página, não interessa que ela não o soubesse já.
            if !lido.isEmpty, fala.noLido("Afirmação: «\(f)»\n\nO que leste confirma esta afirmação?") ?? 0 > 0 {
                continue
            }
            o.append(Objeccao(frase: f, porque: "afirmas isto, mas não está no que sabes nem no que leste, e tu própria duvidas", grave: true))
        }
        for (f, nega, falhados, certos) in await conferir(r, lido.isEmpty ? [] : factos + lido, t.inteira) where !o.contains(where: { $0.frase == f }) {
            if nega { o.append(Objeccao(frase: f, porque: "o que leste nega isto: lê outra vez, com cuidado com os «não» e com o que os autores desmentem", grave: true)) }
            else {
                // Uma dúvida tira o pormenor, e não a frase: por não ter a certeza da Madragoa, calava a vida toda da Severa (2027-01-02).
                let e = await sem(falhados, f, certos: certos)
                for x in Self.frases(e) { conferidas.insert(x) }
                o.append(Objeccao(frase: f, porque: "não está assim no que leste que «\(falhados.joined(separator: "», nem que «"))»", grave: false, emenda: e))
            }
        }
        for f in Self.frases(r) where adjectivoAbusado(f, sabido: contexto) != nil { o.append(Objeccao(frase: f, porque: "usas um adjectivo do ZP em quem ele não o usou", grave: true)) }
        // Dizer que não sabe é uma resposta: devolvê-la era pedir-lhe que inventasse.
        // «Ia buscar a Severa de sege» deu em «a Severa de Sege».
        let partes = contexto.split { !$0.isLetter }, tal = Set(partes)
        for f in Self.frases(r) {
            for w in f.split(whereSeparator: { !$0.isLetter }).dropFirst() where w.first!.isUppercase && w.count > 3 && !tal.contains(w) && tal.contains(Substring(w.lowercased())) {
                o.append(Objeccao(frase: nil, porque: "«\(w)» não é nome de ninguém: no que leste é uma palavra comum, «\(w.lowercased())»", grave: true))
            }
        }
        if t.especie == .pergunta || t.especie == .queixa, r.range(of: "\\bnão (o |a |te |lhe )?(sei|encontr|tenho|conheço)", options: [.regularExpression, .caseInsensitive]) == nil {
            let daApple = await fala.tronco("Pergunta: «\(t.inteira)»\nResposta: «\(r)»", "Verificas se uma resposta trata do que foi perguntado. Não julgas se é verdadeira.", Parecer.self)?.responde ?? true
            let pergunta = "Perguntaram: «\(t.inteira)» Responderam: «\(r)»\n\nA resposta trata do que foi perguntado, ou diz que não sabe?"
            let doGemma = fala.peso(pergunta) > 0, doAMALIA = fala.lingua.map { $0.impressao(de: pergunta, sistema: "Responde apenas com «Sim» ou «Não».") > 0 } ?? doGemma
            prova("   responde? Apple \(daApple), Gemma \(doGemma), AMALIA \(doAMALIA)")
            if [daApple, doGemma, doAMALIA].filter({ $0 }).count < 2 { o.append(Objeccao(frase: nil, porque: "não respondes ao que ele perguntou, que foi: «\(t.inteira)». Responde a isso logo na primeira frase, ou diz que não sabes", grave: false)) }
        }
        for f in banais(r, a: t, notas: notas, lido: lido) where !o.contains(where: { $0.frase == f }) { o.append(Objeccao(frase: f, porque: "isto é banal ou repetido, e dir-se-ia de qualquer um: diz o que é particular a este caso, ou nada", grave: false)) }
        if r.range(of: Self.tradicional, options: [.regularExpression, .caseInsensitive]) != nil, t.inteira.range(of: Self.tradicional, options: [.regularExpression, .caseInsensitive]) == nil { o.append(Objeccao(frase: nil, porque: "o ZP não gosta de «fado tradicional», que fixa demasiado o género: tira essas palavras, e não o classifiques de outra maneira", grave: false)) }
        if r.range(of: Self.cerimonia, options: .regularExpression) != nil { o.append(Objeccao(frase: nil, porque: "ao ZP trata-se sempre por tu: nunca «você» nem «o senhor»", grave: false)) }
        return o
    }
    static let naoSabe = "\\bnão (o |a |te |lhe )?(sei|encontr|tenho|conheço)"
    static let tradicional = "\\bfados? (mais )?tradiciona(l|is)\\b"
    static let cerimonia = "\\b([Vv]ocês?|[Oo] senhor|[Aa] senhora)\\b"
    // O faro do AMALIA. A primeira frase de uma resposta é muitas vezes previsível por estar certa.
    // A que assenta no que ela leu, ou que traz nomes do que sabe, informa, mesmo que já a tenha
    // dito: sem isto, metade das respostas certas do exame voltava atrás por banal (2027-01-01).
    func banais(_ r: String, a t: Triagem, notas: String, lido: [String]) -> [String] {
        if !t.licao.isEmpty || t.especie == .queixa { return [] }   // um exemplo que ele pediu não tem de ser novidade
        if !lido.isEmpty { return Self.frases(r).filter { $0.range(of: Self.feitas + "|" + Self.porAi, options: [.regularExpression, .caseInsensitive]) != nil } }
        let fs = Self.frases(r).filter { f in
            !f.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).dropFirst().contains { ($0.first!.isUppercase || $0.first!.isNumber) && $0.count > 2 && $0 != "ZP" && notas.contains($0) }
        }
        let l = lugaresComuns(r, frase: t.inteira, sabido: notas) + bordoes(r, frase: t.inteira, notas: notas)
        return fs.enumerated().filter { l.contains($0.element) && !(t.especie == .pergunta && $0.offset == 0) }.map(\.element)
    }

    // MARK: A conversa entre os três

    // O Gemma pensa, os três apontam, e ele emenda: duas voltas, no máximo. O que for
    // falso e teimar em ficar, sai. nil se não sobrar nada que se possa dizer.
    func pensar(_ t: Triagem, pedido: String, antes: [String], contexto: String, notas: String, factos: [String], lido: [String]) async -> String? {
        conferidas = []; fala.jaLido = antes + [pedido]
        defer { fala.jaLido = nil }
        guard var r = await fala.responder(antes + [pedido + "]"], Self.quemE, temperatura: t.especie == .ensina ? 0.4 : 0.2, maximo: t.especie == .pergunta ? 800 : 260) else { return nil }
        var o: [Objeccao] = []
        for volta in 0...2 {
            r = noPortuguesDoZP(r.replacingOccurrences(of: "\\s*\\[[^\\]]{0,120}\\]", with: "", options: .regularExpression))
            r = nomesCertos(datasCertas(r, lido), lido)
            prova("PENSOU (\(volta)): \(r)")
            o = await objeccoes(r, a: t, contexto: contexto, notas: notas, factos: factos, lido: lido)
            for x in o { prova("   devolvida: \(x.frase ?? "") — \(x.porque)\(x.emenda.map { " → «\($0)»" } ?? "")") }
            for x in o { if let f = x.frase, let e = x.emenda { r = r.replacingOccurrences(of: f, with: e) } }
            o.removeAll { $0.emenda != nil }
            r = r.replacingOccurrences(of: "  +", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            if o.isEmpty || volta == 2 || (volta == 1 && !o.contains(where: \.grave)) { break }
            r = await fala.responder(antes + [pedido + "\n\nIas responder: «\(r)» Devolveram-te isso, com estes reparos:\n- " + o.map { ($0.frase.map { "«\($0)»: " } ?? "") + $0.porque }.joined(separator: "\n- ") + "\nEscreve a resposta outra vez, já emendada, sem falares dos reparos\(t.especie == .pergunta ? ", e sem encurtares o resto" : "").]"], Self.quemE, temperatura: 0.2, maximo: t.especie == .pergunta ? 800 : 260) ?? r
        }
        let fora = Set(o.filter { $0.grave || $0.frase != nil && Self.frases(r).count > 1 }.compactMap(\.frase))
        let fica = Self.frases(r).filter { !fora.contains($0) }.joined(separator: " ")
        return fica.count < 8 ? nil : fica
    }

    // Só o Gemma e o AMALIA, para não esperar pelos três a cada volta da fala.
    func responde(_ r: String, a pergunta: String) -> Bool {
        let p = "Perguntaram: «\(pergunta)» Responderam: «\(r)»\n\nA resposta trata do que foi perguntado, ou diz que não sabe?"
        return fala.peso(p) > 0 || fala.lingua?.impressao(de: p, sistema: "Responde apenas com «Sim» ou «Não».") ?? -1 > 0
    }

    // O que o AMALIA disse, frase a frase, contra o que o Gemma pensou: o da Apple primeiro, e o Gemma se ele duvidar.
    func trocadas(_ d: String, _ ideia: String) async -> String? {
        for f in Self.frases(d) where f.count > 20 && !ideia.contains(f) {
            if await fala.confirmaApple(f, ideia) { continue }
            if fala.peso("Texto: «\(ideia)»\n\nAfirmação: «\(f)»\n\nO texto confirma esta afirmação?") < 0 { return f }
        }
        return nil
    }

    // O AMALIA di-lo à maneira dela, e o Gemma ouve: se mudou o sentido, calou a resposta
    // ou trouxe gente nova, volta atrás com a razão. À segunda, fica a frase do Gemma.
    func falar(_ ideia: String, a t: Triagem, frase: String, factos: [String], lido: [String], antes: [String], contexto: String, notas: String) async -> String {
        if t.especie == .queixa, ideia.count < 90 { return ideia }
        var sem = ""
        // Uma resposta comprida leva quase um minuto a dizer: se ao falar sai mal, fica a que o Gemma escreveu.
        // E vai logo só com a ideia: já traz tudo, e reler a página são mais quinze segundos.
        let comprida = ideia.count > 500
        for volta in 0..<(comprida ? 1 : 2) {
            // À segunda vai só com a ideia: era das notas e dos livros que tirava o que não devia.
            let d = noPortuguesDoZP(fala.articular(ideia, frase: t.inteira, notas: volta == 0 && !comprida ? factos : [], lido: volta == 0 && !comprida ? lido : [], antes: antes, sem: sem, larga: perguntaLarga || t.especie == .pergunta))
            if d == ideia { if volta == 0 { sem = "acrescentaste coisas que não pensaste"; continue } else { return ideia } }
            var porque: String?
            if d.contains("[") || d.range(of: Self.cerimonia, options: .regularExpression) != nil { porque = "trata o ZP por tu, e não escrevas parênteses rectos" }
            else if d.range(of: Self.naoSabe, options: [.regularExpression, .caseInsensitive]) != nil, ideia.range(of: Self.naoSabe, options: [.regularExpression, .caseInsensitive]) == nil { porque = "disseste que não sabias, e sabes" }
            else if let f = duvidosas(d, contexto + " " + ideia).first { porque = "«\(f)» não está no que pensas" }
            else if t.especie == .pergunta || t.especie == .queixa, case let p = t.especie == .queixa ? ultimaPergunta : t.inteira, !responde(d, a: p), responde(ideia, a: p) { porque = "calaste a resposta à pergunta dele: di-la logo" }
            else if let f = banais(d, a: t, notas: notas, lido: lido).first { porque = "«\(f)» diz-se de qualquer fadista" }
            // Medido com trinta e duas falas verdadeiras (2027-01-01): apanhou todas as que mudavam o sentido
            // («não por paixão», uma Barbuda chamada Maria Barbosa), e deixou passar as fiéis.
            else if let f = await trocadas(d, ideia) { porque = "«\(f)» não é o que pensas: trocaste alguém, ou alguma data" }
            else if fala.peso("Texto: «\(ideia)»\n\nVersão: «\(d)»\n\nTudo o que a versão afirma está no texto?") < 0.3
                || fala.peso("Uma pessoa pensou: «\(ideia)»\n\nOutra contou-o assim: «\(d)»\n\nAo contá-lo, a segunda afirmou alguma coisa que a primeira não pensou?") > 0.5 { porque = "acrescentaste ou mudaste coisas que não estão no que pensas" }
            else if d.range(of: Self.tradicional, options: [.regularExpression, .caseInsensitive]) != nil { porque = "o ZP não gosta de «fado tradicional»: tira essas palavras, e não o classifiques de outra maneira" }
            else if ideia.count > 160, d.count * 10 < ideia.count * 7 { porque = "calaste parte do que pensas: conta-o todo" }
            guard let p = porque else { return d }
            prova("FALA devolvida: \(d) — \(p)"); sem = p
        }
        return ideia
    }

    // MARK: A resposta

    func dizer(_ frase: String, antes: [String], tocar: Int?, triada: Triagem? = nil) async -> [String: Any] {
        func fica(_ dita: String, aprendeu: Bool = false) -> [String: Any] {
            let f = mesesComMaiuscula(dita)
            for (q, t) in [("zp", frase), ("joana", f)] { memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES (?, ?, ?)", [q, t, iso.string(from: Date())]) }
            return ["aprendeu": aprendeu, "fim": f]
        }
        var t: Triagem
        if let triada { t = triada } else { t = await triar(frase, antes: antes) }
        if t.especie != .fonte { fontes = []; lidas = [] }
        switch t.especie {
        case .cumprimento:
            let r = await fala.responder(antes + [frase + "\n\n[É só um cumprimento. Responde-lhe com outro, em meia dúzia de palavras.]"], Self.quemE, maximo: 40, aParte: true) ?? ""
            let d = noPortuguesDoZP(r)
            return fica(d.isEmpty || d.range(of: Self.cerimonia, options: .regularExpression) != nil ? "Olá, ZP." : d)
        case .corrige:
            if let f = emendar(frase) { return fica(f, aprendeu: true) }
            t.especie = .ensina
        case .fonte:
            return fica(fontes.isEmpty ? "Não foi de nenhum livro que tenha à mão: é o que me ficou, e posso estar enganada."
                        : "Li-o em \(enumerar(fontes.map { $0.replacingOccurrences(of: "um texto que o ZP me mostrou, e que reviu", with: "um texto que tu me mostraste, e que reviste") })).")
        case .pergunta:
            if let f = respostaDaFicha(frase) { return fica(f) }   // as palavras dele, e modelo nenhum
        default: break
        }
        // Uma queixa não é matéria de música: é ela que volta atrás, à pergunta que ficou por responder.
        let porResponder = t.especie != .queixa ? "" : ultimaPergunta.isEmpty && antes.count >= 2 ? antes[antes.count - 2] : ultimaPergunta
        perguntaLarga = [.pergunta, .queixa].contains(t.especie) && fala.encefalo != nil && fala.peso("Numa conversa, perguntaram: «\(t.especie == .queixa ? porResponder : t.inteira)»\n\nPara responder bem é preciso contar, descrever ou explicar, e não basta um nome, um número, uma data ou um sim?") > 0
        if t.especie == .pergunta { prova("PERGUNTA \(perguntaLarga ? "LARGA" : "CURTA")") }
        let procura = t.especie == .queixa ? porResponder + " " + t.inteira : t.inteira
        let ditas = mencoes(procura), outros = gente(procura, ditas)
        // «De que ano é o Com que voz?»: sem aspas, lia-se «o Com».
        for m in ditas.musicas {
            let n = semParenteses(M[m[0]].titulo)
            if n.contains(" "), !palavrasEntreAspas(t.inteira).contains(palavras(n)), let g = t.inteira.range(of: n, options: [.caseInsensitive, .diacriticInsensitive]) { t.inteira.replaceSubrange(g, with: "«\(n)»") }
        }
        if t.especie == .pergunta { ultimaPergunta = t.inteira }
        if let m = ditas.musicas.first?.first { fio = "«\(semParenteses(M[m].titulo))», por \(porQuem(m))" }
        var (factos, ms, as_) = reunir(procura, tocar)
        if t.especie == .ensina {
            aprender(frase, sobre: t.inteira)
            // Uma lição sobre um nome guarda-se e mais nada: um nome é só um nome (regra do ZP).
            if frase.count < 400, frase.range(of: Self.deNome, options: [.regularExpression, .caseInsensitive]) != nil, let quem = outros.first ?? as_.first?.0 { return fica("Fica guardado, para quando se falar de \(quem).", aprendeu: true) }
            if let f = await oQueAprendi(frase, ms.first?.first.map { "«\(semParenteses(M[$0].titulo))», por \(porQuem($0))" } ?? "") { return fica(f, aprendeu: true) }
            factos = reunir(procura, tocar).factos
        }
        var saida: [String: Any] = ["aprendeu": t.especie == .ensina || !t.licao.isEmpty], extra = ""
        if !t.licao.isEmpty {
            aprender(t.licao, sobre: t.inteira)
            extra += "\nAo perguntar, ele ensinou-te isto, que é verdade: «\(t.licao)» Parte daí para lhe responderes ao que pede."
        }
        if t.especie == .ensina {
            extra += "\nO que ele acabou de dizer é verdade, e já o guardaste. Não o contradigas: mostra em poucas palavras que percebeste, e diz o que isso te sugere." + ((fala.impressao(frase) ?? 0) < -0.7 ? " Tu julgavas o contrário: aceita, mas diz-lho com franqueza, numa frase." : "")
        }
        if t.especie == .queixa { extra += "\nA última pergunta dele foi: «\(porResponder.prefix(600))» Se a tua última resposta estava certa e completa, reconhece só que foi ele quem te ensinou isso, em poucas palavras, e mais nada. Se não, tem razão em queixar-se: reconhece a falha em poucas palavras e responde agora a tudo o que essa pergunta pede, com o que está nas notas e no que leste; se a resposta não estiver aqui, diz que não a encontras." }
        // «Porque fala tão pouco?» (o ZP, 2027-01-02): as instruções pediam-lhe três frases, fosse qual fosse a pergunta.
        // «Os Beatles separaram-se?» «Sim» está certo e é inútil: obriga-o a perguntar quando, como e porquê.
        // A resposta completa traz dentro as perguntas que se seguiriam.
        seguintes = ""
        if t.especie == .pergunta, fala.encefalo != nil {
            seguintes = (await fala.responder(["Perguntaram: «\(t.inteira)»"], "Escreve as três perguntas que uma pessoa curiosa e entendida faria logo a seguir a esta, uma por linha, completas e com os nomes por extenso. Não respondas. Exemplo, para «O Eusébio jogou no Benfica?»: «Em que anos jogou o Eusébio no Benfica?», «Como foi o Eusébio parar ao Benfica?», «O que ganhou o Eusébio no Benfica?»", temperatura: 0, maximo: 110, aParte: true) ?? "").components(separatedBy: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " «»-–•|0123456789.")) }.filter { $0.hasSuffix("?") }.prefix(3).joined(separator: " ")
            prova("SEGUINTES: \(seguintes)")
            extra += "\nResponde primeiro, e sem rodeios, ao que ele perguntou. Depois, na mesma fala, adianta-te ao que ele perguntaria a seguir: \(seguintes) Responde só às que as notas e as leituras esclareçam, e cala as outras sem o dizeres. Tens \(perguntaLarga ? "seis a dez" : "quatro a oito") frases, se houver matéria para elas. Sabes muito mais do que quem pergunta, e vê-se nos pormenores: datas com dia e mês, nomes completos, títulos, lugares, números, quem fez o quê e por que ordem, e as distinções que os outros confundem (o que foi gravado e o que foi publicado, quem compôs e quem cantou). És escrupulosa: não arredondas, não juntas duas coisas numa, e só dizes o que está nas notas ou nas leituras. Prefere o que só se pode dizer deste caso ao que serviria para qualquer outro. Não cites fontes, não enchas e não repitas; se a matéria é pouca, diz pouco."
        }
        if t.especie == .musica {
            let l = lista(t.inteira, ms, as_, tocar)
            if l.count > 1 {
                let f = minha.appending(path: "conversa.m3u8")
                try? ("#EXTM3U\n" + l.map { "#EXTINF:\(Int(M[$0].duracao)),\(M[$0].artista) - \(M[$0].titulo)\n\(M[$0].linha)\n" }.joined()).write(to: f, atomically: true, encoding: .utf8)
                saida["lista"] = f.path; saida["faixas"] = l.map { "\(M[$0].artista) — \(M[$0].titulo)" }
                extra += "\nFizeste-lhe uma lista com \(l.count) músicas, que começa com \(enumerar(l.prefix(4).map { "«\(semParenteses(M[$0].titulo))» por \(porQuem($0))" })). A lista já está feita e ele já a vê: diz-lhe só, numa frase, que lha fizeste e como começa."
            } else { extra += "\nEle pediu música, mas não percebeste qual: pergunta-lhe." }
        }
        // As notas vão com a fala, e não com as instruções: assim só se lê de novo o que é novo.
        var notas = (factos.isEmpty ? "\n\n[Não tens notas sobre isto." : "\n\n[Notas tuas:\n- " + factos.joined(separator: "\n- ")) + extra
        if t.inteira != frase { notas += "\nO que ele quer dizer, por extenso: «\(t.inteira)»" }
        // Com a letra à frente, os livros só confundem: respondiam com versos de outra.
        // Se as notas já respondem, não se vai aos livros.
        // De um artista, as notas dizem o que ele tem e ouve, e não quem é: aí vai-se sempre ler.
        let chega = outros.isEmpty && !factos.isEmpty && (as_.isEmpty || t.especie != .pergunta) && fala.peso("Notas:\n- \(factos.joined(separator: "\n- ").prefix(5000))\n\nPergunta: «\(procura)»\n\nA resposta a esta pergunta está toda nas notas?") > 0
        if chega { prova("AS NOTAS CHEGAM") }
        var lido = chega || ![.pergunta, .queixa].contains(t.especie) || factos.contains(where: { $0.hasPrefix("A letra de «") }) ? []
            : await investigar(procura, outros.isEmpty ? ms.map { semParenteses(M[$0[0]].titulo) } + as_.map(\.0) : outros + as_.map(\.0), gente: outros)
        let soNotas = notas
        func comLeituras() { notas = soNotas
        if !outros.isEmpty, lido.isEmpty, t.especie == .pergunta { notas += "\nNão tens nada sobre \(enumerar(outros)): se não o souberes ao certo, diz-lhe simplesmente que não sabes, e não fales de outra coisa." }
        if !lido.isEmpty { notas += "\n\nDo que leste, e que pode ou não responder:\n- " + lido.joined(separator: "\n- ") }
        if lido.contains(where: { $0.hasPrefix("[") && !$0.hasPrefix("[Wikipédia") }) { notas += Self.epocas }
        if lido.contains(where: { $0.hasPrefix("[Wikipédia") }) { notas += "\nA Wikipédia vale menos do que o que o ZP te ensinou e do que os livros: se os contradisser, sobretudo num ano, não escolhas calada: dá as duas versões, e diz que não concordam. Não a nomeies, a não ser que ele pergunte." }
        }
        comLeituras()
        prova("SABE:\n- " + factos.map { String($0.prefix(260)) }.joined(separator: "\n- ") + "\nLEU:\n- " + lido.map { String($0.prefix(260)) }.joined(separator: "\n- "))
        var contexto = notas + " " + antes.joined(separator: " ") + " " + frase
        paraTreino = (Self.quemE, (antes + [frase + notas + "]"]).joined(separator: "\n\n"))
        guard fala.ha else { saida["fim"] = "Hoje não consigo pensar."; saida["falhou"] = true; return saida }
        var r = "Não sei o bastante disso para te responder, e prefiro não inventar."
        var pensado = await pensar(t, pedido: frase + notas, antes: antes, contexto: contexto, notas: notas, factos: factos, lido: lido)
        // As notas pareciam chegar, e ela diz que lhe falta alguma coisa: vai então aos livros.
        if chega, t.especie != .musica, pensado == nil || fala.peso("Perguntaram: «\(t.inteira)» Responderam: «\(pensado!)»\n\nQuem responde diz que lhe falta alguma informação, ou que alguma coisa não consta?") > 0 {
            prova("AFINAL NÃO CHEGAVAM")
            lido = await investigar(procura, outros.isEmpty ? ms.map { semParenteses(M[$0[0]].titulo) } + as_.map(\.0) : outros + as_.map(\.0), gente: outros)
            if !lido.isEmpty {
                comLeituras(); contexto = notas + " " + antes.joined(separator: " ") + " " + frase
                pensado = await pensar(t, pedido: frase + notas, antes: antes, contexto: contexto, notas: notas, factos: factos, lido: lido) ?? pensado
            }
        }
        if let ideia = pensado {
            r = await falar(ideia, a: t, frase: frase, factos: factos, lido: lido, antes: antes, contexto: contexto, notas: notas)
        } else if t.especie != .pergunta { r = "Percebido." }
        apontarFontes(r)
        return saida.merging(fica(r, aprendeu: t.especie == .ensina || !t.licao.isEmpty)) { _, n in n }
    }
}
