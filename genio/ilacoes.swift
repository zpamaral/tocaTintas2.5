//
//  ilacoes.swift
//
//  O que ela faz com o que acaba de aprender: diz o que aprendeu, a que é que isso
//  se liga do que já sabia, e o que daí conclui (pedido do ZP, 2027-01-01).
//  As ligações procuram-se na memória, e não se pedem ao modelo, que as inventava;
//  ele escolhe uma e tira a ilação. Escreve-se várias vezes e fica a melhor: a
//  demora não incomoda. A ilação é dela: diz-se, mas não se guarda como facto.
//

import Foundation

extension Cerebro {
    // Os nomes de gente: duas ou mais maiúsculas seguidas, fora dos títulos.
    static func nomesDeGente(_ t: String) -> [String] {
        let sem = t.replacingOccurrences(of: "«[^»]*»", with: "·", options: .regularExpression)
        let r = try! NSRegularExpression(pattern: "\\p{Lu}\\p{Ll}[\\p{L}’'-]+(?: (?:(?:d[aeo]s?|e) )?\\p{Lu}[\\p{L}’'-]+)+")
        var l: [String] = []
        for m in r.matches(in: sem, range: NSRange(sem.startIndex..., in: sem)) {
            let n = String(sem[Range(m.range, in: sem)!])
            if !l.contains(n), n.range(of: "^(Fado|Género|Autoria|Letra|Música|Compositor|Sobre|Mesm[oa]|Pel[oa]|Estados|Parque|Casa|Rua|Bairro)\\b", options: .regularExpression) == nil { l.append(n) }
        }
        return Array(l.prefix(8))
    }

    func fadosBase(_ t: String) -> [String] {
        let dita = " " + palavras(t) + " "
        let nomes = Set(memoria.factos("relacao = 'melodia'").map(\.objecto).filter { !$0.hasPrefix("«") }).union(["Menor", "Corrido", "Mouraria"])
        return Array(nomes.filter { dita.contains(" fado " + palavras($0) + " ") }.sorted().prefix(3))
    }
    // O que ela já sabia e que toca no que acabou de ler. De cada lado, uma frase.
    func ligacoes(_ texto_: String, _ sobreQue: String) -> (notas: [String], prontas: [String: String]) {
        var prontas: [String: String] = [:]   // as que já estão ditas de maneira a servir, se ela não se sair bem
        let tudo = sobreQue + ". " + texto_
        var r: [String] = []
        let ditas = mencoes(sobreQue.isEmpty ? texto_ : sobreQue)
        let minhas = Set(ditas.musicas.flatMap { $0 }.map(cancao)), ja = " " + palavras(tudo) + " "
        func irmas(_ n: String) {
            // Uma de cada canção, e das que ele não acabou de nomear.
            var vistas = Set<String>()
            let o = familia(n).filter { k in let t = palavras(semParenteses(M[k].titulo)); return !minhas.contains(cancao(k)) && !ja.contains(" \(t) ") && !t.hasPrefix("fado " + palavras(n)) && vistas.insert(t).inserted }
                .sorted { M[$0].total > M[$1].total }.prefix(4).map { "«\(semParenteses(M[$0].titulo))», por \(porQuem($0))" }
            guard !o.isEmpty else { return }
            let t = "Na melodia do Fado \(n) cantam-se também \(enumerar(Array(o)))."
            r.append(t); prontas[t] = "\(enumerar(Array(o.prefix(2)))), que também se \(o.count > 1 ? "cantam" : "canta") na melodia do Fado \(n)"   // com o nome: o texto pode falar de duas
        }
        for m in ditas.musicas.prefix(2) {
            guard let i = m.first else { continue }
            // A mesma melodia com outras letras.
            if let n = melodiaDe(i) { irmas(n) }
            // A mesma canção por outras vozes.
            let t = palavras(semParenteses(M[i].titulo))
            if t.count > 5 {
                let o = Array(Set((titulosDitos[t] ?? []).filter { simples(M[$0].artista) != simples(M[i].artista) && M[$0].genero == M[i].genero }.map(porQuem))).sorted().prefix(5)
                if !o.isEmpty { r.append("«\(semParenteses(M[i].titulo))» está também na fonoteca por \(enumerar(Array(o))).") }
            }
            r += sobreALetra(cancao(i), comTexto: false)
            // O que o ZP já disse de outras de quem a canta.
            let quem = simples(M[i].artista)
            for f in memoria.factos("sujeito LIKE ? AND origem = 'zp' AND relacao IN ('estilo', 'melodia', 'nota') AND length(objecto) < 400", [quem + "|%"]).reversed().filter({ !minhas.contains($0.sujeito) && $0.objecto != "fado" }).prefix(5) {
                guard let k = daCancao[f.sujeito]?.first, !ja.contains(" \(palavras(semParenteses(M[k].titulo))) ") else { continue }
                let n = "«\(semParenteses(M[k].titulo))», também por \(porQuem(k))"
                r.append(f.relacao == "nota" ? "De \(n), o ZP disse: «\(f.objecto)»" : f.relacao == "melodia" ? "\(n), canta-se na melodia do Fado \(f.objecto)." : "Para o ZP, \(n), \(f.objecto.hasPrefix("não") ? f.objecto : "é " + f.objecto).")
            }
        }
        // Outro fado de quem canta um dos do texto: o elo é a voz, e diz-se.
        var vozes = Set<String>()
        for m in ditas.musicas + mencoes(texto_).musicas {
            guard let i = m.first, vozes.insert(simples(M[i].artista)).inserted else { continue }
            let o = memoria.factos("sujeito LIKE ? AND relacao = 'melodia'", [simples(M[i].artista) + "|%"]).reversed().filter { f in
                guard !f.objecto.hasPrefix("«"), let k = daCancao[f.sujeito]?.first else { return false }
                return !ja.contains(" \(palavras(semParenteses(M[k].titulo))) ") && !ja.contains(" fado \(palavras(f.objecto)) ")
            }
            for f in o.prefix(2) {
                let k = daCancao[f.sujeito]!.first!, t = "«\(semParenteses(M[k].titulo))», também de \(porQuem(k)), canta-se na melodia do Fado \(f.objecto)."
                r.append(t); prontas[t] = "«\(semParenteses(M[k].titulo))», também de \(porQuem(k)), que se canta na melodia do Fado \(f.objecto)"
            }
        }
        // Os fados-base de que o texto fala: quem mais os canta, e o que se lê sobre eles.
        for n in fadosBase(texto_) {
            irmas(n)
            var k = 0
            memoria.faz("SELECT p.texto FROM passagens p WHERE passagens MATCH ? AND p.livro NOT LIKE 'colado:%' LIMIT 60", ["\"\(palavras(Self.forma(n)))\" AND fado"]) { s in
                guard k < 3, let f = Self.frases(texto(s, 0)).first(where: { let x = " " + self.palavras($0) + " "; return x.contains(" fado \(self.palavras(n)) ") }), f.count > 60, f.count < 380 else { return }
                r.append("Do Fado \(n), li: «\(f)»"); k += 1
            }
        }
        // As pessoas de que o texto fala, noutros textos, nas notas dele e nos livros.
        for n in Self.nomesDeGente(tudo) where !palavras(sobreQue).contains(palavras(n)) {
            let p = palavras(n); var achadas = 0
            // A frase, com a canção de que ela fala: «Título» (Quem), à cabeça dela ou sozinha
            // na frase anterior. O texto de onde veio pode ser sobre outra.
            func juntar(_ cru: String, _ de: String, _ assunto: String? = nil) {
                guard achadas < 2 else { return }
                let fs = Self.frases(cru)
                for (k, f) in fs.enumerated() where (" " + palavras(f) + " ").contains(" \(p) ") && f.range(of: "^(Sim|Não|Ambas|Ambos)\\b", options: .regularExpression) == nil && f.count > 30 && f.count < 420 && !ja.contains(" \(palavras(f)) ") {
                    let cabeca = #/^«([^»]+)» ?\(([^)]+)\) ?[:.]? */#
                    var dela: (String, String)?, resto = f
                    if let m = f.firstMatch(of: cabeca) { dela = (String(m.1), String(m.2)); resto = String(f[m.range.upperBound...]) }
                    else if k > 0, !f.contains("«"), let m = fs[k - 1].firstMatch(of: cabeca), fs[k - 1][m.range.upperBound...].isEmpty { dela = (String(m.1), String(m.2)) }
                    if resto.count < 20 { continue }
                    if let d = dela, ja.contains(" \(palavras(d.0)) ") { continue }   // dessa acabou ele de falar
                    let sobre = dela.map { ", sobre «\($0.0)», por \($0.1)" } ?? (f.contains("«") ? "" : assunto.map { ", sobre " + $0 } ?? "")
                    let t = "\(de)\(sobre): «\(resto)»"
                    if !r.contains(t) { r.append(t); achadas += 1 }
                    return
                }
            }
            for f in memoria.factos("relacao = 'nota' AND origem = 'zp' AND length(objecto) < 900") where !minhas.contains(f.sujeito) { juntar(f.objecto, "De \(n), disse-me o ZP") }
            memoria.faz("SELECT p.texto, p.livro FROM passagens p WHERE passagens MATCH ? LIMIT 40", ["\"\(palavras(Self.forma(n)))\""]) { s in
                let t = texto(s, 0), colado = texto(s, 1).hasPrefix("colado:")
                let assunto = t.firstMatch(of: #/^Sobre ((?:O disco )?«[^»]+», (?:por|de) [^:]+):/#).map { String($0.1) }
                if let a = assunto, self.palavras(a) == self.palavras(sobreQue) { return }
                juntar(assunto == nil ? t : String(t.drop { $0 != ":" }.dropFirst()), colado ? "De \(n), num texto que o ZP reviu" : "De \(n), li", assunto)
            }
            if let a = artistasDitos[p], !palavras(sobreQue).contains(p) {
                let o = a.sorted { M[$0].total > M[$1].total }.prefix(3).map { "«\(semParenteses(M[$0].titulo))»" }
                r.append("\(n) está na fonoteca como intérprete, com \(enumerar(Array(NSOrderedSet(array: Array(o))) as! [String])).")
            }
        }
        // As lições gerais que partilhem palavras raras.
        let raras = Set(palavras(tudo).split(separator: " ").filter { $0.count > 6 })
        for f in memoria.factos("relacao = 'nota' AND sujeito = 'geral' AND length(objecto) < 500") where Set(palavras(f.objecto).split(separator: " ")).intersection(raras).count > 1 && !ja.contains(" \(palavras(f.objecto)) ") { r.append("Em geral, o ZP ensinou-me: «\(f.objecto)»") }
        return (Array((Array(NSOrderedSet(array: r)) as! [String]).prefix(14)), prontas)
    }

    // «Aprendi que… Isto liga com… e sugere que…»; nil se não lhe saiu nada que preste.
    func oQueAprendi(_ t: String, _ sobreQue: String) async -> String? {
        guard fala.encefalo != nil else { return nil }
        let (sabe, prontas) = ligacoes(t, sobreQue), lista = sabe.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n")
        let prova = getenv("ZP_PROVA") != nil
        if prova { aviso("LIGAÇÕES:\n\(lista)") }
        let sistema = """
            És a Joana, lisboeta, culta, viva e perspicaz; conheces a fundo o fado e o jazz e falas com o ZP, teu amigo, por tu, em português de Portugal. \
            Ele acabou de te ensinar uma coisa. Diz-lhe o que aprendeste, a que se liga do que já sabias, e o que TU concluis daí. Escreve só três linhas, cada uma com uma frase curta:
            APRENDI: o essencial do que ele te disse, com os nomes, sem o comentar. Começa a meio da frase, para se ler depois de «Aprendi que».
            LIGA: o número da ligação mais inesperada e reveladora das que te dou, uma barra, e a ligação dita por palavras tuas, para se ler depois de «Isto liga com»: começa por uma pessoa, uma canção ou uma coisa que NÃO venha no que ele te acabou de ensinar, e diz sempre PORQUE é que uma puxa a outra, com «, pois…», «, também de…» ou «, que também…», nomeando o que têm em comum (a pessoa, a melodia, o poeta). Escreve uma frase tua, inteira e limpa: não copies a nota nem digas que ta mostraram. Só o que lá está. Se nenhuma vier a propósito, escreve NADA.
            SUGERE: uma ilação tua, que não esteja em lado nenhum, tirada de juntares as duas coisas: uma causa, um contraste, um padrão, uma suspeita que se possa confirmar. Concreta, esperta, com uma ponta de malícia ou UMA imagem do dia-a-dia, nunca duas, que diga porquê e não só como (o que atrai, o que custa, o que se ganha), em menos de vinte e cinco palavras e sem palavras de ensaio (estrutura, estrutural, factor, elemento, autoridade, validar, ícone, funciona como). Para se ler depois de «e sugere que».
            Se usares uma imagem, compara dentro do MESMO género: som com som, casa com casa, caminho com caminho. Escolhe primeiro um género, e tira dele as duas pontas: «o grito da viela» dá em «gemido de salão», e nunca em «banquete». Sem imagem nenhuma também serve, e muitas vezes é melhor: um padrão que ninguém notou vale mais do que uma comparação.
            Não inventes nomes, datas nem factos. Nada de elogios, de generalidades («mostra a riqueza do fado»), nem de dizer outra vez o que já está dito. Evita a palavra «tradicional», e não fales de moldes, esqueletos, paredes nem obras. Que uma melodia do fado serve a várias letras, e que cada um a canta à sua maneira, já toda a gente sabe: não concluas isso, conclui alguma coisa sobre AQUELAS pessoas ou AQUELAS canções. A ilação é sobre a música e quem a fez, e nunca sobre o que o ZP prefere.
            Por exemplo, para o jazz:
            APRENDI: «Impressions», do John Coltrane, assenta em dois modos e não numa sequência de acordes.
            LIGA: 2 | «So What», do Miles Davis, pois tem a mesma planta de trinta e dois compassos, e era o Coltrane quem lá tocava.
            SUGERE: o Coltrane só se atreveu a parar tanto tempo num acorde porque já o tinha feito com o Miles, quando o risco era do outro.
            """
        let (emendas, gastas, usadas) = jeito()
        let pedido = (emendas.isEmpty ? "" : "O ZP já te emendou ilações. Repara no que ele mudou e porquê, para lhe apanhares o jeito; não lhe repitas as palavras nem as imagens, que essas já têm dono:\n\(emendas)\n\n") + (usadas.isEmpty ? "" : "Palavras gastas, que não podes usar na linha SUGERE: \(usadas).\n\n") + "O que o ZP te ensinou\(sobreQue.isEmpty ? "" : ", sobre \(sobreQue)"): «\(t.prefix(5000))»\n\nO que já sabias:\n\(lista.isEmpty ? "(nada que toque nisto)" : lista)"
        paraTreino = (sistema, pedido)
        func peso(_ p: String) -> Double { let v = fala.encefalo!.impressao(de: p, sistema: "Responde apenas com «Sim» ou «Não»."); return v.isFinite ? Double(v) : -9 }
        func limpo(_ x: String) -> String { noPortuguesDoZP(x).trimmingCharacters(in: CharacterSet(charactersIn: " .;,\n")) }
        let contexto = t + " " + sobreQue + " " + lista
        var melhor: (Double, String)?
        let t0 = Date()
        for temperatura: Float in [0.4, 0.8, 1.0, 1.1] {
            if melhor?.0 ?? -9 >= 5.2 || melhor != nil && Date().timeIntervalSince(t0) > 50 { break }   // esta já serve
            guard let c = await fala.responder([pedido], sistema, temperatura: temperatura, maximo: 260, aParte: true) else { continue }
            if prova { aviso("  · " + c.replacingOccurrences(of: "\n", with: " ⁄ ")) }
            func linha(_ k: String) -> String? { c.components(separatedBy: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix(k + ":") }.map { limpo(String($0.drop { $0 != ":" }.dropFirst()).replacingOccurrences(of: "^\\s*(e )?(isto )?(sugere que|aprendi que|liga com) ", with: "", options: [.regularExpression, .caseInsensitive])) } }
            guard let a = linha("APRENDI"), let s = linha("SUGERE").map(Self.semRabo), a.count > 15, s.count > 15 else { continue }
            var liga: String?, nota = 0.0
            if let l = linha("LIGA"), let n = l.firstMatch(of: #/^\[?(\d+)\]?\s*\|\s*(.+)$/#), let k = Int(n.1), k >= 1, k <= sabe.count {
                let x = String(n.2), v = confirmada(x, t, sabe) ? 1 : peso("Factos:\n\(t.prefix(1500))\n\(lista.prefix(5000))\n\nAfirmação: \(x).\n\nOs factos confirmam a afirmação?")   // medido a 2027-01-01: assim, nenhuma falsa passou
                // E tem de trazer alguma coisa de fora (a canção por que começa não pode ser das que ele acabou de dizer), e de se ler bem.
                let repete = x.firstMatch(of: #/^[^«]{0,12}«([^»]+)»/#).map { (" " + palavras(t + " " + sobreQue) + " ").contains(" \(palavras(String($0.1))) ") } ?? false
                let remendada = x.range(of: Self.remendo, options: [.regularExpression, .caseInsensitive]) != nil, mas = duvidosas(x + ".", contexto)
                // Se se lê bem, não se pergunta ao modelo: recusava as boas (−0,8 a «…, pois Francisco José Marques é o compositor de ambos»).
                let inteira = x.count > 20 && x.count < 220 && x.filter({ $0 == "«" }).count == x.filter({ $0 == "»" }).count && !x.contains(":") && !x.contains(";")
                    && x.range(of: "^(«|\\p{Lu}|(o|a|os|as) )", options: .regularExpression) != nil && x.range(of: "[.!?]\\s+\\p{Lu}", options: .regularExpression) == nil
                if prova { aviso(String(format: "    liga: certa %.1f", v) + (inteira ? "" : ", partida") + (repete ? ", repete" : "") + (remendada ? ", remendada" : "") + (mas.isEmpty ? "" : ", duvidosas: \(mas)")) }
                if v > 0, inteira, !repete, !remendada, mas.isEmpty {
                    liga = x
                    // Sem dizer porquê, vale menos do que uma que o diga.
                    let porque = x.range(of: "\\b(pois|porque|também|ambos|ambas|mesm[oa]s?)\\b", options: [.regularExpression, .caseInsensitive]) != nil
                    nota += (Self.nova(" " + x, t + " " + sobreQue) != nil ? 3 : 1) - (porque ? 0 : 1.5)
                }
                if liga == nil, let x = prontas[sabe[k - 1]] { liga = x; nota += x.contains("também se cant") ? 2 : 0.5 }
            }
            if liga == nil, let x = sabe.compactMap({ prontas[$0] }).first(where: { $0.contains("também se cant") }) { liga = x; nota += 1.5 }   // ser da mesma voz, só por si, é pouco
            // O que aprendeu tem de ser o que ele disse; a ilação pode ser ousada, mas não pode dizer o contrário nem trazer gente nova.
            let fiel = peso("Alguém ensinou isto: «\(t.prefix(3000))» Está certo resumi-lo assim: «\(a)»?")
            if fiel <= 0 || Self.nova(s, contexto) != nil { if prova { aviso("  fora (\(fiel), \(Self.nova(s, contexto) ?? "")): \(a) | \(s)") }; continue }
            // De um texto geral que não se liga a nada do que sabe, não se tira moral nenhuma.
            if liga == nil, sobreQue.isEmpty { return "Aprendi que \(a.prefix(1).lowercased() == a.prefix(1) || a.hasPrefix("«") ? a : ["O", "A", "Os", "As", "Um", "Uma", "No", "Na", "Em", "Há"].contains(String(a.split(separator: " ")[0])) ? a.prefix(1).lowercased() + a.dropFirst() : a)." }
            nota += fiel
            if peso("Factos: «\(t.prefix(1500)) \(liga ?? "")» A conclusão «\(s)» contradiz estes factos?") > 0 { nota -= 4 }
            nota += 2 * max(-1, min(1, peso("Factos: «\(t.prefix(1500)) \(liga ?? "")» Uma pessoa concluiu: «\(s)» É uma conclusão concreta e inteligente, que se percebe de onde vem e que não repete apenas os factos?")))
            let ps = Set(palavras(s).split(separator: " ").map(String.init).filter { $0.count > 4 }), pa = Set(palavras(a + " " + (liga ?? "")).split(separator: " ").map(String.init))
            if !ps.isEmpty { nota -= 2 * Double(ps.intersection(pa).count) / Double(ps.count) }   // repetir não é concluir
            if s.range(of: Self.feitas + "|riqueza|versatil|intemporal|essência|profund|importância|autêntic|diversidade|complexidade|evolu|estrutura|fa(c)?tor\\b|elemento|autoridade|valida|ícone|icónic|funciona como|transição|neutr", options: [.regularExpression, .caseInsensitive]) != nil { nota -= 2 }
            // Nem papagaio dele, nem disco riscado: as imagens usadas há pouco custam caro.
            let repetidas = raizes(s).subtracting(raizes(contexto)).intersection(gastas)
            nota -= 1.2 * Double(min(repetidas.count, 4))
            if prova, !repetidas.isEmpty { aviso("    gastas: \(repetidas.sorted().joined(separator: ", "))") }
            // A ilação é sobre a música, e não sobre o gosto dele; e de obras está ela servida.
            if s.range(of: "\\bZP\\b", options: .regularExpression) != nil { nota -= 4 }
            if s.range(of: "\\b(molde|esqueleto|gesso|cimento|tijolo|alicerce|parede|construção|terreno|jardim|planta as )", options: [.regularExpression, .caseInsensitive]) != nil { nota -= 2.5 }
            if s.count > 190 { nota -= 1 }
            // A conclusão de sempre: a melodia fica, e cada um muda-lhe a roupa.
            if s.range(of: Self.deSempre, options: [.regularExpression, .caseInsensitive]) != nil { nota -= 2; if prova { aviso("    de sempre") } }
            let g = await generosDaImagem(s)
            if Set(g.map(\.1)).count > 1 { nota -= 2; if prova { aviso("    géneros: " + g.map { "\($0.0) = \($0.1)" }.joined(separator: ", ")) } }
            nota -= 1.5 * Double(s.range(of: Self.porAi, options: [.regularExpression, .caseInsensitive]) != nil ? 1 : 0)
            func desce(_ x: String) -> String {   // «que A melodia» → «que a melodia»
                guard let p = x.split(separator: " ").first, ["O", "A", "Os", "As", "Um", "Uma", "Há", "É", "Esta", "Este", "No", "Na", "Em", "Foi", "São"].contains(String(p)) else { return x }
                return x.prefix(1).lowercased() + x.dropFirst()
            }
            let dito = "Aprendi que \(desce(a)). " + (liga.map { "Isto liga com \(desce($0)), e sugere que \(desce(s))." } ?? "Isto sugere que \(desce(s)).")
            if prova { aviso(String(format: "  %.1f  ", nota) + dito) }
            if nota > melhor?.0 ?? -9 { melhor = (nota, dito) }
        }
        return melhor?.1
    }
    // Comparar dentro do mesmo género (regra do ZP, 2027-01-01): som com som, mesa com mesa.
    // Julgar se duas imagens condizem, o modelo não sabe; dizer de que género é cada palavra,
    // uma a uma, é mais fácil. Quem compara é o programa.
    static let generosDeImagem = ["som", "mesa", "casa", "roupa", "corpo", "caminho", "terra", "mar", "luz", "jogo", "dinheiro", "guerra", "amor", "escrita"]
    func generosDaImagem(_ s: String) async -> [(String, String)] {
        let sistema = """
            Dão-te uma frase sobre música. Indica só as palavras usadas em sentido figurado (imagens, metáforas, comparações), uma por linha, com o género da coisa no sentido próprio: «palavra = género». \
            Os géneros são só estes: \(Self.generosDeImagem.joined(separator: ", ")). Mesa é comida e bebida; casa é construção, portas e chaves; terra é campo, flores e jardins; som é voz, grito e gemido. \
            Não indiques as palavras em sentido próprio (melodia, fado, letra, canção, cantar, poeta, nomes de pessoas). Se não houver nenhuma imagem, escreve NADA.
            """
        guard let c = await fala.responder(["Frase: «\(s)»"], sistema, temperatura: 0.1, maximo: 120, aParte: true) else { return [] }
        let la = " " + palavras(s) + " "
        return c.components(separatedBy: "\n").compactMap { l in
            let x = l.components(separatedBy: "="); guard x.count == 2 else { return nil }
            let p = palavras(x[0]), g = x[1].trimmingCharacters(in: CharacterSet(charactersIn: " .;,*«»")).lowercased()
            guard !p.isEmpty, la.contains(" \(p) "), Self.generosDeImagem.contains(g), g != "amor",
                  p.range(of: "^(dor|dores|saudade|tristeza|alegria|magoa|alma|paixao|medo|lagrimas?|coracao)$", options: .regularExpression) == nil else { return nil }   // sentir não é imagem
            return (p, ["caminho", "mar"].contains(g) ? "terra" : g)   // o rio, a margem e o passeio são da mesma paisagem
        }
    }
    // «X», pois Fulano escreveu a letra de ambos: Fulano tem de estar, com esse papel, no que
    // ele ensinou e na nota que fala de «X». Não se pergunta ao modelo, que recusava metade das certas.
    func confirmada(_ x: String, _ t: String, _ sabe: [String]) -> Bool {
        guard let titulo = x.firstMatch(of: #/«([^»]+)»/#).map({ palavras(String($0.1)) }), let r = x.range(of: ", pois ") else { return false }
        let razao = String(x[r.upperBound...]), gente = Self.nomesDeGente(razao)
        guard gente.count == 1, !razao.contains("«"), razao.range(of: "\\b(ambos|ambas|também|dois|duas)\\b", options: .regularExpression) != nil else { return false }
        let papeis = ["\\b(letras?|poemas?|versos?|escreveu)\\b", "\\b(melodias?|música|compôs|compositor|compost[oa]s?)\\b"].filter { razao.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
        guard papeis.count == 1 else { return false }
        let p = " \(palavras(gente[0])) "
        func tem(_ f: String) -> Bool { (" " + palavras(f) + " ").contains(p) && f.range(of: papeis[0], options: [.regularExpression, .caseInsensitive]) != nil }
        return Self.frases(t).contains(where: tem) && sabe.contains { (" " + palavras($0) + " ").contains(" \(titulo) ") && tem($0) }
    }
    static let deSempre = "\\b(cada (um|uma|qual|poeta|intérprete|voz|letra|fadista|cantor)|diferentes (poetas|intérpretes|vozes|letras)|(trocar?|trocando|mudar?|mudando) (apenas|só|de|a|o)|apenas (muda|troca|escolhe))\\b"
    static let remendo = "já me tinhas (mostrado|dito)|\\) ?:|a propósito de|^sim\\b|incluído no"

    // As emendas dele às ilações dela, e as palavras das últimas ilações, de um e de outro.
    func jeito() -> (emendas: String, gastas: Set<String>, usadas: String) {
        func ilacao(_ t: String) -> String? { t.range(of: "sugere que ").map { String(t[$0.upperBound...]) } }
        var l: [String] = [], g = Set<String>(), ditas: [String] = []
        memoria.faz("SELECT resposta, preferida FROM treino WHERE boa = 0 AND preferida IS NOT NULL ORDER BY id DESC LIMIT 12") {
            func ligacao(_ t: String) -> String? { t.firstMatch(of: #/Isto liga com (.+?),? e sugere que /#).map { String($0.1) } }
            if l.count < 4, let a = ligacao(texto($0, 0)), let b = ligacao(texto($0, 1)), a != b { l.append("- Ligaste: «\(a)» Ele pôs: «\(b)»") }
            guard let a = ilacao(texto($0, 0)), let b = ilacao(texto($0, 1)), a != b else { return }
            if l.count < 3 { l.append("- Escreveste: «\(a)» Ele pôs: «\(b)»") }
            g.formUnion(self.raizes(a)); g.formUnion(self.raizes(b))
        }
        memoria.faz("SELECT texto FROM conversa WHERE quem = 'joana' AND texto LIKE '%sugere que %' ORDER BY id DESC LIMIT 12") { if let i = ilacao(texto($0, 0)) { g.formUnion(self.raizes(i)); ditas.append(i) } }
        // Por inteiro, para lhe dizer quais são; sem os nomes próprios.
        var vistas = Set<String>()
        let usadas = ditas.prefix(8).flatMap { $0.split { !$0.isLetter }.map(String.init) }.filter { x in
            x.count > 4 && x.first!.isLowercase && self.raizes(x).count == 1 && vistas.insert(self.raizes(x).first!).inserted
        }
        return (l.joined(separator: "\n"), g, usadas.prefix(50).joined(separator: ", "))
    }
    // «Vestir», «veste» e «vestido» contam como a mesma.
    func raizes(_ t: String) -> Set<String> {
        let vulgares: Set<String> = ["quand", "apena", "sempr", "porqu", "melod", "music", "canta", "fados", "poeta", "letra", "mesma", "mesmo", "outra", "outro", "sobre", "entre", "aquel", "propr", "ainda", "tambe"]
        return Set(palavras(t).split(separator: " ").filter { $0.count > 4 }.map { String($0.prefix(5)) }).subtracting(vulgares)
    }
    // A segunda comparação, pendurada no fim, quase sempre contradiz a primeira («como quem
    // muda o menu num restaurante fixo», em cima de um esqueleto). O modelo não dá por isso:
    // perguntado, achou-a tão certa como as boas (2027-01-01). Corta-se, se o resto se aguentar.
    static func semRabo(_ s: String) -> String {
        guard let r = s.range(of: ",? (tal )?como (quem|se|um|uma|uns|umas) [^,]*$", options: .regularExpression) else { return s }
        let cabeca = String(s[..<r.lowerBound])
        return cabeca.count >= 75 ? cabeca : s
    }
    // Gente ou números que ninguém lhe disse.
    static func nova(_ dito: String, _ sabido: String) -> String? {
        let la = simples(sabido)
        for r in ["(?<!^)\\b\\p{Lu}[\\p{L}’'-]+", "\\d+"] {
            for m in try! NSRegularExpression(pattern: r).matches(in: dito, range: NSRange(dito.startIndex..., in: dito)) { let x = String(dito[Range(m.range, in: dito)!]); if !la.contains(simples(x)) { return x } }
        }
        return nil
    }
}
