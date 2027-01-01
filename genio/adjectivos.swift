//
//  adjectivos.swift
//
//  Os adjectivos do ZP. Um adjectivo dele não se procura no dicionário: o sentido
//  está na maneira como o usa. Cada um tem uma ficha com os usos (de quem, de quê,
//  se o afirmou ou o negou, a razão que deu e a frase inteira), feita só com
//  palavras dele. O modelo aponta a razão; o código confirma que está na frase.
//  Quando lhe pediram um sentido por palavras suas, inventou-o (2027-01-01).
//  O sentido escreve-o o ZP, se quiser, na folha de revisão. A Joana não o aplica a
//  ninguém a quem ele não o tenha aplicado.
//
//  E o inibidor: uma frase que o modelo diria de olhos fechados é um lugar-comum.
//

import Foundation
import SQLite3

extension Cerebro {
    func abrirFichas() {
        memoria.faz("CREATE TABLE IF NOT EXISTS adjectivos (id INTEGER PRIMARY KEY, raiz TEXT NOT NULL, palavra TEXT NOT NULL, coisa TEXT, sujeito TEXT NOT NULL, nega INTEGER NOT NULL, razao TEXT, frase TEXT NOT NULL, quando TEXT NOT NULL, UNIQUE (raiz, sujeito, frase))")
        memoria.faz("CREATE TABLE IF NOT EXISTS sentidos (id INTEGER PRIMARY KEY, raiz TEXT NOT NULL, palavra TEXT NOT NULL, sentido TEXT NOT NULL, origem TEXT NOT NULL, usos INTEGER NOT NULL, quando TEXT NOT NULL)")
        memoria.faz("CREATE TABLE IF NOT EXISTS notas_digeridas (facto INTEGER PRIMARY KEY)")
    }
    // castiço, castiça, castiços: a mesma ficha. «Redondinha» e «redonda» não são.
    static func raiz(_ p: String) -> String {
        var r = p.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter }
        if r.hasSuffix("s"), r.count > 4 { r.removeLast() }
        if r.count > 3, let u = r.last, "aoe".contains(u) { r.removeLast() }
        return r
    }
    static let semFicha: Set<String> = Set(["bom", "boa", "mau", "má", "grande", "maior", "melhor", "pior", "novo", "nova", "velho", "português", "portuguesa", "tradicional", "musical", "primeiro", "último", "outro", "mesmo", "próprio", "diferente", "semelhante", "igual", "independente", "melódico", "homónimo", "certo", "errado", "fado"].map(raiz))

    struct Uso { let palavra: String, coisa: String, sujeito: String, nega: Bool, razao: String, frase: String }
    func usos(_ raiz: String) -> [Uso] {
        var r: [Uso] = []
        memoria.faz("SELECT palavra, coisa, sujeito, nega, frase, COALESCE(razao, '') FROM adjectivos WHERE raiz = ? ORDER BY id", [raiz]) { r.append(Uso(palavra: texto($0, 0), coisa: texto($0, 1), sujeito: texto($0, 2), nega: sqlite3_column_int($0, 3) != 0, razao: texto($0, 5), frase: texto($0, 4))) }
        return r
    }
    func sentido(_ raiz: String) -> (texto: String, dele: Bool, usos: Int)? {
        var r: (String, Bool, Int)?
        memoria.faz("SELECT sentido, origem, usos FROM sentidos WHERE raiz = ? ORDER BY origem = 'zp' DESC, id DESC LIMIT 1", [raiz]) { r = (texto($0, 0), texto($0, 1) == "zp", Int(sqlite3_column_int($0, 2))) }
        return r
    }
    var raizes: Set<String> {
        var r = Set<String>()
        memoria.faz("SELECT DISTINCT raiz FROM adjectivos") { r.insert(texto($0, 0)) }
        return r
    }

    // Lê o que ele ensinou desde a última vez. Faz-se depois de responder e no estudo.
    func digerirAdjectivos(maximo: Int = 3) async {
        guard fala.encefalo != nil else { return }
        abrirFichas()
        var notas: [(Int, String)] = []
        memoria.faz("SELECT MIN(id), objecto FROM factos WHERE relacao = 'nota' AND origem = 'zp' AND vale = 1 AND length(objecto) < 700 GROUP BY objecto HAVING MAX(id) NOT IN (SELECT facto FROM notas_digeridas) AND MIN(id) NOT IN (SELECT facto FROM notas_digeridas) ORDER BY 1 DESC LIMIT ?", [maximo]) { notas.append((Int(sqlite3_column_int64($0, 0)), texto($0, 1))) }
        var mexidas = Set<String>()
        for (id, frase) in notas {
            let r = await fala.responder(["Frase: «\(frase)»"], """
                Da frase de um ouvinte de música, tira os adjectivos com que ele caracteriza uma voz, uma maneira de cantar ou de tocar, um músico, uma música, um disco ou uma gravação. \
                Escreve uma linha por adjectivo, assim: adjectivo | o que qualifica (voz, canto, pessoa, música, disco ou gravação) | de quem ou de quê, com o nome completo que estiver na frase | sim, ou não se ele diz que não o é | as palavras da frase que dizem porquê, copiadas à letra, ou um traço se ele não o disser. \
                Conta também a gíria e os diminutivos. Se o adjectivo servir para dois nomes, escreve uma linha para cada um. Copia o adjectivo tal como está na frase. Deixa de fora os que só classificam (tradicional, português, primeiro). Uma recusa conta tanto como uma afirmação. Exemplos: «A Fulana não é doce: grita as notas todas.» dá «doce | pessoa | Fulana | não | grita as notas todas»; «O Beltrano é seco porque corta os finais.» dá «seco | pessoa | Beltrano | sim | corta os finais». Se não houver nenhum, escreve só: nada.
                """, temperatura: 0, maximo: 260, aParte: true) ?? ""
            if getenv("ZP_PROVA") != nil { aviso("FRASE: \(frase.prefix(90))\n\(r)") }
            let daFrase = Set(frase.split { !$0.isLetter }.map { Self.raiz(String($0)) }), dita = " " + palavras(frase) + " "
            for l in r.split(separator: "\n") {
                var c = l.split(separator: "|").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " «»-*.")) }
                if c.count == 4 { c.append("") }
                guard c.count == 5 else { continue }
                c[0] = semParenteses(c[0]).trimmingCharacters(in: .whitespaces)
                c[2] = c[2].replacingOccurrences(of: "^((d[aeo]s?|[OAoa]s?) )+", with: "", options: .regularExpression)
                let coisa = ["cantar": "canto", "canta": "canto", "cantou": "canto", "fadistas": "pessoa", "cantores": "pessoa", "som": "gravação", "fadista": "pessoa", "cantor": "pessoa", "interpretação": "canto"][c[1].lowercased()] ?? c[1].lowercased()
                guard !c[0].contains(" "), c[0].count > 3 else { continue }
                let z = Self.raiz(c[0]), quem = palavras(c[2])
                if quem.split(separator: " ").contains(where: { Self.raiz(String($0)) == z }) { continue }   // da Severa não ser severa não se tira adjectivo nenhum
                guard daFrase.contains(z), !Self.semFicha.contains(z), !quem.isEmpty, quem.split(separator: " ").allSatisfy({ dita.contains(" \($0) ") }) else { continue }
// «castiços» guarda-se «castiço», e cada fadista tem o seu uso.
                let palavra = c[0].lowercased().hasSuffix("s") && c[0].count > 5 && !c[0].lowercased().hasSuffix("es") ? String(c[0].lowercased().dropLast()) : c[0].lowercased()
                let razao = palavras(c[4]).split(separator: " ").count >= 2 && dita.contains(" \(palavras(c[4])) ") && Self.raiz(c[4]) != z ? c[4] : ""
                let cada = c[2].components(separatedBy: " e ").map { $0.replacingOccurrences(of: "^[oa]s? ", with: "", options: .regularExpression) }
                let partes = cada.allSatisfy { artistasDitos[palavras($0)] != nil } ? cada : [c[2]]
                for quem in partes {
                    memoria.faz("INSERT OR IGNORE INTO adjectivos (raiz, palavra, coisa, sujeito, nega, razao, frase, quando) VALUES (?,?,?,?,?,?,?,?)", [z, palavra, coisa, quem, palavras(c[3]) == "nao" ? 1 : 0, razao, frase, iso.string(from: Date())])
                }
                mexidas.insert(z)
            }
            memoria.faz("INSERT OR IGNORE INTO notas_digeridas VALUES (?)", [id])
        }
        for z in mexidas.sorted() { comporSentido(z) }
        perguntarPorContraste()
    }

    // A ficha, só com o que ele disse.
    func ficha(_ z: String) -> String {
        let u = usos(z)
        func quem(_ n: Bool) -> [String] { Array(NSOrderedSet(array: u.filter { $0.nega == n }.map(\.sujeito))) as! [String] }
        func porque(_ n: Bool) -> String {
            let p = Array(NSOrderedSet(array: u.filter { $0.nega == n && !$0.razao.isEmpty }.map { "«\($0.razao)»" })) as! [String]
            return p.isEmpty ? "." : ": \(enumerar(Array(p.prefix(4))))."
        }
        let sim = quem(false), nao = quem(true)
        return [sim.isEmpty ? "" : "Disseste-o de \(enumerar(sim))\(porque(false))", nao.isEmpty ? "" : "Para ti, não o \(nao.count == 1 ? "é" : "são") \(enumerar(nao))\(porque(true))"].filter { !$0.isEmpty }.joined(separator: " ")
    }
    // «O que é, para mim, um fadista castiço?» Responde a ficha, e modelo nenhum:
    // com ela na mão, o Gemma foi buscar uma definição aos livros e atribuiu-lha.
    func respostaDaFicha(_ frase: String) -> String? {
        guard frase.range(of: "\\b(o que (é|são|quer(es|o)? dizer|significa|entend)|que (quer(es|o)? dizer|significa)|quem (é|são)|a quem)\\b", options: [.regularExpression, .caseInsensitive]) != nil, frase.count < 120 else { return nil }
        abrirFichas()
        guard let z = Set(frase.split { !$0.isLetter }.map { Self.raiz(String($0)) }).intersection(raizes).sorted().first, let p = usos(z).first?.palavra else { return nil }
        if let s = sentido(z) { return "«\(p.prefix(1).uppercased() + p.dropFirst())», ensinaste-mo assim: «\(s.texto)» \(ficha(z))" }
        return "Ainda não me disseste o que é «\(p)»; só sei como usas a palavra. \(ficha(z))"
    }
    // Com três usos, ou com uma recusa, já vale a pena ele dizer o que a palavra quer dizer.
    func comporSentido(_ z: String) {
        let u = usos(z), ha = sentido(z)
        guard u.count >= 3 || u.count >= 2 && u.contains(where: \.nega), ha.map({ u.count >= $0.usos + 2 }) ?? true else { return }
        let sobre = "o adjectivo «\(u[0].palavra)»"
        abrirEstante()
        memoria.faz("DELETE FROM por_rever WHERE visto = 0 AND sobre = ?", [sobre])
        deixarPorRever((ha.map { $0.texto + "\n\n" } ?? "") + ficha(z), sobre)
        aviso("adjectivos: «\(u[0].palavra)», \(u.count) usos: \(ficha(z))")
    }
    // A emenda dele fica, e vale mais do que tudo o que ela compuser.
    func guardarSentido(_ t: String, _ sobre: String) -> String? {
        guard let p = sobre.firstMatch(of: #/^o adjectivo «([^»]+)»/#).map({ String($0.1) }) else { return nil }
        abrirFichas()
        let z = Self.raiz(p)
        memoria.faz("INSERT INTO sentidos (raiz, palavra, sentido, origem, usos, quando) VALUES (?,?,?,'zp',?,?)", [z, p, t, usos(z).count, iso.string(from: Date())])
        return "Fica assim a ficha de «\(p)»."
    }

    // Uma de cada vez, uma por dia, e por contraste: nunca «o que é castiço?».
    func perguntarPorContraste() {
        var ocupada = false
        memoria.faz("SELECT 1 FROM perguntas WHERE relacao = 'adjectivo' AND (resposta IS NULL OR feita_em > ?)", [iso.string(from: Date().addingTimeInterval(-86400))]) { _ in ocupada = true }
        if ocupada { return }
        var todos: [(raiz: String, palavra: String, sujeito: String, nega: Bool)] = []
        memoria.faz("SELECT raiz, palavra, sujeito, nega FROM adjectivos WHERE coisa NOT IN ('disco', 'gravação') ORDER BY id DESC") { todos.append((texto($0, 0), texto($0, 1), texto($0, 2), sqlite3_column_int($0, 3) != 0)) }
        func artista(_ s: String) -> String? { artistasDitos[palavras(s).replacingOccurrences(of: "^(o|a) ", with: "", options: .regularExpression)].map { M[$0[0]].artista } }
        for z in Array(NSOrderedSet(array: todos.map(\.raiz))) as! [String] {
            let sim = Array(NSOrderedSet(array: todos.filter { $0.raiz == z && !$0.nega }.compactMap { artista($0.sujeito) })) as! [String]
            let ja = Set(todos.filter { $0.raiz == z }.compactMap { artista($0.sujeito) })
            guard sim.count >= 2, let p = todos.first(where: { $0.raiz == z })?.palavra else { continue }
            for o in todos where o.raiz != z && !o.nega {
                guard let a = artista(o.sujeito), !ja.contains(a) else { continue }
                var feita = false
                memoria.faz("SELECT 1 FROM perguntas WHERE chave = ?", ["adjectivo|\(z)|\(simples(a))"]) { _ in feita = true }
                if feita { continue }
                perguntar("adjectivo|\(z)|\(simples(a))", "Já disseste «\(p)» de \(enumerar(Array(sim.prefix(3)))). De \(a) disseste «\(o.palavra)»: também lhe chamarias «\(p)»?", z, "adjectivo", a, peso: 1.5, (congruencia: nil, apoio: 1))
                return
            }
        }
    }
    func responderAdjectivo(_ z: String, _ a: String, _ valor: String, _ pergunta: String, _ razao: String = "") {
        abrirFichas()
        guard valor != "não sei", let p = usos(z).first?.palavra else { return }
        memoria.faz("INSERT OR IGNORE INTO adjectivos (raiz, palavra, coisa, sujeito, nega, razao, frase, quando) VALUES (?,?,'pessoa',?,?,?,?,?)", [z, p, a, valor == "não" ? 1 : 0, razao, "\(pergunta) \(valor == "sim" ? "Sim" : "Não").", iso.string(from: Date())])
    }

    // O que vai para a conversa quando uma palavra dessas aparece.
    func sobreAdjectivos(_ frase: String) -> [String] {
        abrirFichas()
        var r: [String] = []
        for z in Set(frase.split { !$0.isLetter }.map { Self.raiz(String($0)) }).intersection(raizes).sorted().prefix(3) {
            guard let p = usos(z).first?.palavra else { continue }
            var t = "«\(p)» é palavra tua, ZP. \(ficha(z))"
            if let s = sentido(z) { t += " Já me disseste o que queres dizer com ela: «\(s.texto)»" } else { t += " Ainda não me disseste o que queres dizer com ela: não a sei definir, só sei de quem a disseste e porquê." }
            r.append(t)
        }
        return r
    }
    // Um adjectivo dele, posto em quem ele não o pôs; nil se nenhum.
    func adjectivoAbusado(_ dito: String, sabido: String) -> String? {
        let minhas = raizes
        if minhas.isEmpty { return nil }
        let conhecidas = Set(sabido.split { !$0.isLetter }.map { Self.raiz(String($0)) })
        for f in Self.frases(dito) {
            let quem = mencoes(f).artistas.map { simples($0.0) }
            for w in f.split(whereSeparator: { !$0.isLetter }).map(String.init) {
                let z = Self.raiz(w); guard minhas.contains(z) else { continue }
                if !conhecidas.contains(z) { return w }
                let postos = Set(usos(z).filter { !$0.nega }.flatMap { mencoes($0.sujeito).artistas.map { simples($0.0) } + [simples($0.sujeito)] })
                if !quem.isEmpty, quem.allSatisfy({ !postos.contains($0) }) { return w }
            }
        }
        return nil
    }

    // MARK: O inibidor

    static func frases(_ t: String) -> [String] {
        var r: [String] = []
        t.enumerateSubstrings(in: t.startIndex..., options: .bySentences) { f, _, _, _ in if let f = f?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty { r.append(f) } }
        return r
    }
    // Medido a 2027-01-01 com vinte frases: com substância, todas abaixo de −4,1;
    // lugares-comuns, oito em dez acima de −4,0. Os outros dois apanha-os a lista.
    static let kPrevisivel = -4.05
    static let feitas = "\\b(aquel[ea] (sabor|tom|alma|sentimento|toque)|com (muita |toda a )?alma|tem alma|dá-lhe (a )?(alma|vida)|alma do fado|fascinante|melancolia intrínseca|sentimento puro|vem de dentro|como se o bairro|conversa de rua|desabafo sincero|não deixa ninguém indiferente|carga (dramática|emocional))\\b"
    // O bordão: o que ela já disse noutras respostas, e volta a dizer porque se lê a
    // si própria na conversa («não é uma melodia que já ande por aí», 2027-01-01).
    // Seis palavras seguidas, das que o ZP não disse nem vêm nas notas; classificar
    // («é um fado-canção de revista») diz-se as vezes que for preciso.
    func peugadas(_ t: String) -> Set<String> {
        let w = palavras(t).split(separator: " ").map(String.init); guard w.count >= 6 else { return [] }
        return Set((0...(w.count - 6)).map { w[$0..<($0 + 6)].joined(separator: " ") }.filter { !$0.contains("fado cancao") })
    }
    // O que ela disse antes vai com a conversa para os modelos: vai sem o bordão.
    static func semBordao(_ t: String) -> String {
        t.replacingOccurrences(of: "[,;]?\\s*(e |mas |que )?[^.,;]*" + porAi, with: "", options: [.regularExpression, .caseInsensitive])
    }
    static let porAi = "\\band(a|e|am|em|ava|avam|asse|ar) por a[íi]\\b"
    func bordoes(_ dito: String, frase: String, notas: String) -> [String] {
        var antigas = Set<String>()
        memoria.faz("SELECT texto FROM conversa WHERE quem = 'joana' ORDER BY id DESC LIMIT 60") { antigas.formUnion(self.peugadas(texto($0, 0))) }
        antigas.subtract(peugadas(frase)); antigas.subtract(peugadas(notas))
        return Self.frases(dito).filter { f in
            if f.range(of: Self.porAi, options: [.regularExpression, .caseInsensitive]) != nil { return true }
            // Confessar que não se sabe diz-se sempre da mesma maneira.
            if f.range(of: "\\bnão (o |a |te |lhe )?(sei|ouvi|conheço|encontro|tenho)\\b", options: [.regularExpression, .caseInsensitive]) != nil { return false }
            return !peugadas(f).isDisjoint(with: antigas)
        }
    }
    func lugaresComuns(_ dito: String, frase: String, sabido: String) -> [String] {
        guard let l = fala.lingua else { return [] }
        let perguntado = palavras(frase), sabe = " " + palavras(sabido) + " "
        return Self.frases(dito).filter { f in
            let w = f.split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init)
            if w.count < 7 { return false }
            // Confessar que não se sabe, ou classificar, não é lugar-comum.
            if f.range(of: "\\b(não (o |a |te |lhe )?(sei|ouvi|conheço|encontro|tenho)|fado-canção|composição|estrutura melódica|variante|versão|versões|melodia d[oe])\\b", options: [.regularExpression, .caseInsensitive]) != nil { return false }
            if f.range(of: Self.feitas, options: [.regularExpression, .caseInsensitive]) != nil { return sabido.range(of: f) == nil }
            // Uma frase que traz um nome, um número ou um título novo informa, por mais simples que seja.
            if w.enumerated().contains(where: { k, x in k > 0 && (x.first!.isUppercase || x.first!.isNumber) && x != "ZP" && !perguntado.contains(palavras(x)) && sabe.contains(" \(palavras(x)) ") }) { return false }
            let p = l.previsao(de: f, a: ["O que achas deste fado e de quem o canta?"], sistema: "És portuguesa, de Lisboa, e gostas de fado.")
            return p.isFinite && p > Self.kPrevisivel
        }
    }
    // O límbico quer dizer; isto trava. Primeiro manda-se dizer de outra maneira,
    // e só depois se corta. Calar-se é melhor do que um lugar-comum.
    func travar(_ dita: String, ideia: String, frase: String, sabido: String, notas: String, outra: (String) -> String?) -> String {
        func maus(_ t: String) -> [String] {
            // O que se conta de um livro não é lugar-comum: cortava-se o que o Pimentel dizia da Severa.
            var m = notas.contains(Cerebro.epocas) && frase.contains("?") ? [] : lugaresComuns(t, frase: frase, sabido: sabido)
            for f in bordoes(t, frase: frase, notas: notas) where !m.contains(f) { m.append(f) }
            for f in Self.frases(t) where !m.contains(f) && adjectivoAbusado(f, sabido: sabido) != nil { m.append(f) }
            // A resposta a uma pergunta directa é muitas vezes previsível, e está certa:
            // cortava-se «no soneto de Camões, fado significa destino» (2027-01-01).
            if frase.contains("?"), frase.range(of: "\\b(quem|quando|onde|porque|porquê|por que|qual|quais|quantos|quantas|o que é|quer dizer|significa)\\b", options: [.regularExpression, .caseInsensitive]) != nil, let f = Self.frases(t).first { m.removeAll { $0 == f } }
            return m
        }
        func sem(_ t: String, _ m: [String]) -> String { Self.frases(t).filter { !m.contains($0) }.joined(separator: " ") }
        let m = maus(dita)
        if m.isEmpty { return dita }
        if getenv("ZP_PROVA") != nil { aviso("TRAVADO: \(m.joined(separator: " ⁄ "))") }
        var candidatas = [sem(dita, m)]
        if candidatas[0].count >= 30 { return candidatas[0] }   // o que sobrou basta: repetir custa uns segundos
        if let n = outra(m.joined(separator: " ")) {
            let k = maus(n)
            if k.isEmpty { return n }
            if getenv("ZP_PROVA") != nil { aviso("TRAVADO outra vez: \(k.joined(separator: " ⁄ "))") }
            candidatas.append(sem(n, k))
        }
        candidatas.append(sem(ideia, maus(ideia)))
        if let c = candidatas.first(where: { $0.count >= 12 }) { return c }
        // Não sobrou nada: a mais curta que ela pensou, ou o silêncio de quem ouviu.
        return frase.hasSuffix("?") ? Self.frases(ideia).first ?? ideia : "Percebido."
    }
}
