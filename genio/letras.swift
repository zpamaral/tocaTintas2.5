//
//  letras.swift
//
//  As letras dos fados: as estrofes, a medida dos versos e a rima. É tudo por
//  regras, sem modelo de linguagem, que contam mal. A medida importa porque num
//  fado tradicional é ela que diz em que músicas uma letra cabe.
//
//  Um ficheiro por letra, em genio/letras: «Intérprete — Título.txt» (ou .pdf),
//  um verso por linha, uma linha em branco entre estrofes, e no fim, se se
//  souber, «Letra: …» e «Música: Fado …».
//

import Foundation
import PDFKit

struct Forma: Equatable {
    var estrofes: Int, versos: Int, silabas: Int, rima: String
    var certeza: Double   // que parte dos versos cabe nessa medida
    var nome: String {
        let n = [2: "dísticos", 3: "tercetos", 4: "quadras", 5: "quintilhas", 6: "sextilhas", 7: "sétimas", 8: "oitavas", 10: "décimas"][versos] ?? "estrofes de \(versos) versos"
        let m = [7: "sete sílabas", 10: "dez sílabas", 12: "doze sílabas (alexandrinos)", 5: "cinco sílabas", 6: "seis sílabas", 8: "oito sílabas", 9: "nove sílabas", 11: "onze sílabas"][silabas] ?? "\(silabas) sílabas"
        return "\(estrofes) \(estrofes == 1 ? String(n.dropLast()) : n) de \(m)" + (rima.isEmpty ? "" : ", com rima \(rima)")
    }
    // Duas letras que se podem cantar na mesma música.
    func cabeCom(_ o: Forma) -> Bool { versos == o.versos && silabas == o.silabas }
}

enum Metrica {
    static let vogais = Set("aeiouyáàâãéêíóôõúü"), agudas = Set("áâéêíóôú"), fracas = Set("iu")

    // As sílabas de uma palavra (as vogais de cada uma), qual é a forte, e
    // quantas mais se podem engolir, à portuguesa.
    static func partir(_ crua: String) -> (nucleos: [String], forte: Int, engole: Int) {
        var p = crua.lowercased().precomposedStringWithCanonicalMapping.filter { $0.isLetter }
        for (a, b) in [("qu", "q"), ("gue", "ge"), ("gui", "gi"), ("gué", "gé"), ("guê", "gê"), ("guí", "gí"), ("ü", "u")] { p = p.replacingOccurrences(of: a, with: b) }
        let l = Array(p)
        var nucleos: [String] = [], depois: [Int] = [], i = 0, hiatos = 0
        while i < l.count {
            guard vogais.contains(l[i]) else { i += 1; continue }
            var n = String(l[i]); i += 1
            if i < l.count, vogais.contains(l[i]) {
                let a = l[i - 1], b = l[i]
                let nasal = "ãõ".contains(a) && "oei".contains(b)
                var cai = fracas.contains(b) && a != b && !(fracas.contains(a) && agudas.contains(a))
                if cai {   // ra-iz, ru-im, ra-i-nha, sa-ir: o i e o u ficam sozinhos
                    let c = i + 1 < l.count ? l[i + 1] : " ", d = i + 2 < l.count ? l[i + 2] : " "
                    if c == "n" && d == "h" || "lrzmn".contains(c) && !vogais.contains(d) && !(c == "r" && d == "r") { cai = false }
                }
                if nasal || cai { n.append(b); i += 1 } else { hiatos += 1 }   // ci-ú-me também se diz em duas
            }
            nucleos.append(n); depois.append(i)
        }
        if nucleos.isEmpty { return ([], 0, 0) }
        var forte = nucleos.lastIndex { $0.contains(where: agudas.contains) } ?? -1
        if forte < 0 {
            let fim = p.replacingOccurrences(of: "s$", with: "", options: .regularExpression)
            let grave = ["a", "e", "o", "am", "em", "en"].contains { fim.hasSuffix($0) } && !fim.hasSuffix("ão") && nucleos.last!.count == 1
            forte = grave ? max(nucleos.count - 2, 0) : nucleos.count - 1
        }
        // O «e» mudo antes da sílaba forte cai muitas vezes: esp’rava, p’ra.
        var mudos = 0
        for k in 0..<max(forte, 0) where nucleos[k] == "e" { mudos += 1 }
        return (nucleos, forte, min(hiatos, 1) + mudos)
    }

    // De quantas a quantas sílabas pode um verso ter, até à última forte:
    // «junta» é a menor só com as vogais que se ligam; «engole» vai mais longe.
    static func contar(_ verso: String) -> (junta: Int, engole: Int, cheia: Int)? {
        let limpo = verso.replacingOccurrences(of: "[’'`]", with: "", options: .regularExpression)
        let w = limpo.split { !$0.isLetter }.map(String.init)
        let partes = w.map { (palavra: $0.lowercased(), p: partir($0)) }.filter { !$0.p.nucleos.isEmpty }
        guard let ultima = partes.last else { return nil }
        var cheia = 0, ligadas = 0, engole = 0
        for (k, x) in partes.enumerated() {
            cheia += k == partes.count - 1 ? ultima.p.forte + 1 : x.p.nucleos.count
            engole += x.p.engole
            if k + 1 < partes.count {
                let fim = x.palavra, comeco = partes[k + 1].palavra
                let c = comeco.hasPrefix("h") ? comeco.dropFirst().first : comeco.first
                if let f = fim.last, let c, vogais.contains(c), vogais.contains(f) || fim == "com" { ligadas += 1 }
            }
        }
        return (cheia - ligadas, max(1, cheia - ligadas - engole), cheia)
    }

    // O som do fim do verso, da última vogal forte em diante.
    static func rima(_ verso: String) -> String {
        guard let w = verso.replacingOccurrences(of: "[’'`]", with: "", options: .regularExpression).split(whereSeparator: { !$0.isLetter }).last else { return "" }
        let p = partir(String(w)), l = Array(String(w).lowercased().precomposedStringWithCanonicalMapping)
        var vistos = 0, de = 0, i = 0
        // A mesma partição, mas a guardar onde começa a forte.
        let alvo = p.nucleos[..<max(p.forte, 0)].reduce(0) { $0 + $1.count }
        while i < l.count { if vogais.contains(l[i]), !(i > 0 && l[i] == "u" && "qg".contains(l[i - 1]) && i + 1 < l.count && vogais.contains(l[i + 1])) { if vistos == alvo { de = i; break }; vistos += 1 }; i += 1 }
        var r = String(l[de...])
        for (a, b) in [("ss", "ç"), ("ce", "çe"), ("ci", "çi"), ("z$", "s")] { r = r.replacingOccurrences(of: a, with: b, options: .regularExpression) }
        let nasal = r.contains("ã") || r.contains("õ")
        r = r.folding(options: .diacriticInsensitive, locale: nil).replacingOccurrences(of: "ce", with: "se")
        return (nasal ? "~" : "") + r
    }

    static func forma(_ estrofes: [[String]]) -> Forma? {
        // Os versos que se repetem ao cantar contam uma vez.
        var unicas: [[String]] = []
        func chave(_ e: [String]) -> String { e.map { $0.lowercased().filter(\.isLetter) }.joined(separator: "|") }
        for e in estrofes where !estrofes.contains(where: { $0.count > e.count && ("|" + chave($0) + "|").contains("|" + chave(e) + "|") }) && !unicas.contains(where: { chave($0) == chave(e) }) { unicas.append(e) }
        let versos = unicas.flatMap { $0 }
        guard versos.count >= 4 else { return nil }
        let contas = versos.compactMap(contar)
        // A medida em que cabem mais versos; em empate, a que menos obriga a engolir.
        var melhor = (0, -1.0)
        for n in 4...14 {
            let v = contas.reduce(0.0) { $0 + ($1.junta <= n && n <= $1.cheia ? 1 - 0.02 * Double($1.cheia - n) : $1.engole <= n && n < $1.junta ? 0.6 : 0) }
            if v > melhor.1 { melhor = (n, v) }
        }
        let cabem = contas.filter { $0.engole <= melhor.0 && melhor.0 <= $0.cheia }.count
        let tamanhos = Dictionary(grouping: unicas.map(\.count)) { $0 }.mapValues(\.count), t = tamanhos.max { ($0.value, $0.key) < ($1.value, $1.key) }!.key
        // A rima de cada estrofe, e a mais comum.
        let rimas = unicas.filter { $0.count == t }.map { e -> String in
            var letras: [String: Character] = [:], r = "", sons = e.map(rima)
            sons = sons.map { s in sons.filter { $0 == s }.count > 1 ? s : "—" }   // verso solto
            for s in sons { if s == "—" { r += "–"; continue }; if letras[s] == nil { letras[s] = Character(UnicodeScalar(65 + UInt8(letras.count))) }; r.append(letras[s]!) }
            return r
        }
        let comum = Dictionary(grouping: rimas) { $0 }.max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }!
        return Forma(estrofes: unicas.filter { $0.count == t }.count, versos: t, silabas: melhor.0, rima: comum.value.count * 2 > rimas.count ? comum.key : "", certeza: Double(cabem) / Double(contas.count))
    }
}

struct Letra {
    var artista = "", titulo = "", autor = "", musica = "", estrofes: [[String]] = []
    init?(_ texto: String, nome: String) {
        let n = nome.precomposedStringWithCanonicalMapping.components(separatedBy: " — ")
        guard n.count == 2 else { return nil }
        artista = n[0].trimmingCharacters(in: .whitespaces); titulo = n[1].trimmingCharacters(in: .whitespaces)
        var e: [String] = []
        for crua in texto.precomposedStringWithCanonicalMapping.components(separatedBy: .newlines) + [""] {
            let l = crua.trimmingCharacters(in: .whitespaces)
            if let m = l.firstMatch(of: #/^(Letra|Poema|Música|Musica|Fado)\s*:\s*(.+)$/#.ignoresCase()) {
                if m.1.lowercased().hasPrefix("m") || m.1.lowercased() == "fado" { musica = String(m.2) } else { autor = String(m.2) }
                continue
            }
            if l.isEmpty { if !e.isEmpty { estrofes.append(e); e = [] } } else { e.append(l) }
        }
        if estrofes.isEmpty { return nil }
    }
    var texto: String { estrofes.map { $0.joined(separator: "\n") }.joined(separator: "\n\n") }
    var forma: Forma? { Metrica.forma(estrofes) }
}

// MARK: - Na conversa

extension Cerebro {
    var pastaDasLetras: URL { minha.appending(path: "letras") }

    // Lêem-se de cada vez que a conversa abre: são poucas e pequenas, e ele emenda-as.
    func lerLetras() -> [String: Letra] {
        try? FileManager.default.createDirectory(at: pastaDasLetras, withIntermediateDirectories: true)
        var r: [String: Letra] = [:]
        for u in (try? FileManager.default.contentsOfDirectory(at: pastaDasLetras.resolvingSymlinksInPath(), includingPropertiesForKeys: nil)) ?? [] {
            var t: String?
            switch u.pathExtension.lowercased() {
            case "txt": t = (try? String(contentsOf: u, encoding: .utf8)) ?? (try? String(contentsOf: u, encoding: .isoLatin1))
            case "pdf": t = PDFDocument(url: u)?.string
            default: continue
            }
            guard let t, let l = Letra(t, nome: u.deletingPathExtension().lastPathComponent) else { aviso("letras: não percebi \(u.lastPathComponent)"); continue }
            r[simples(l.artista) + "|" + chaveDoTitulo(l.titulo)] = l
        }
        return r
    }

    // As letras de que se fala, mesmo de canções que não estejam na fonoteca.
    // Uma palavra só («Candeia») conta com maiúscula; de duas iguais, a do artista dito.
    func letrasDitas(_ frase: String) -> [String] {
        let dita = " " + palavras(frase) + " ", grandes = Set(frase.split { !$0.isLetter && !$0.isNumber }.filter { $0.first!.isUppercase }.map { palavras(String($0)) })
        let c = letras.filter { _, l in let t = palavras(semParenteses(l.titulo)); return dita.contains(" \(t) ") && (t.contains(" ") || grandes.contains(t)) }
        return c.filter { k, l in
            let iguais = c.filter { chaveDoTitulo($0.value.titulo) == chaveDoTitulo(l.titulo) }
            let ditos = iguais.filter { dita.contains(" \(palavras($0.value.artista)) ") }
            return ditos.isEmpty || ditos[k] != nil
        }.keys.sorted()
    }

    // O que ela sabe da letra de uma canção. A forma é contada; o resto está escrito.
    func sobreALetra(_ chave: String, comTexto: Bool) -> [String] {
        guard let l = letras[chave] else { return [] }
        var r: [String] = []
        if let f = l.forma, f.certeza >= 0.8 {
            var t = "A letra de «\(l.titulo)» são \(f.nome)."
            let iguais = letras.filter { $0.key != chave && ($0.value.forma.map { $0.certeza >= 0.8 && $0.cabeCom(f) } ?? false) }.map { "«\($0.value.titulo)» (\($0.value.artista))" }.sorted().prefix(5)
            if !iguais.isEmpty { t += " Têm a mesma medida \(enumerar(Array(iguais))): pela métrica, cada uma cabe na música das outras; isso não prova que se cantem na mesma." }
            r.append(t)
        }
        if !l.autor.isEmpty { r.append("A letra de «\(l.titulo)» é de \(l.autor).") }
        if !l.musica.isEmpty { r.append("A música de «\(l.titulo)», segundo a folha da letra: \(l.musica).") }
        if comTexto { r.append("A letra de «\(l.titulo)», como a canta \(l.artista): \(l.estrofes.map { $0.joined(separator: " / ") }.joined(separator: " // ").prefix(1800))") }
        return r
    }

    // «Que letras cabem no Fado Vitória?»: a medida que as letras dessa família têm.
    func medidaDaMelodia(_ nome: String) -> String? {
        let f = letras.filter { k, _ in memoria.factos("sujeito = ? AND relacao = 'melodia'", [k]).first?.objecto == nome }.compactMap { $0.value.forma }.filter { $0.certeza >= 0.8 }
        guard let a = f.first, f.allSatisfy({ $0.cabeCom(a) }) else { return nil }
        let cabem = letras.values.filter { $0.forma?.cabeCom(a) ?? false }.map { "«\($0.titulo)»" }.sorted().prefix(8)
        let medida = a.nome.replacingOccurrences(of: "^\\d+ |, com rima.*$", with: "", options: .regularExpression)
        return "Pelas letras que conheço, no Fado \(nome) cantam-se \(a.estrofes == 1 ? "estrofes como estas: " : "")\(medida). Das que tenho, cabem-lhe na medida \(enumerar(Array(cabem)))."
    }
}
