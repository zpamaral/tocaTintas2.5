#import <Cocoa/Cocoa.h>

// Uma célula de tabela com uma etiqueta centrada na vertical, como na janela
// «A seguir». Uma NSTextField sozinha como vista da célula ocupa a linha toda
// e desenha o texto em cima, desalinhado das riscas alternadas.
static inline NSTableCellView *ZPCelulaDeTexto(NSTableView *tabela, NSUserInterfaceItemIdentifier identificador) {
    NSTableCellView *celula = [tabela makeViewWithIdentifier:identificador owner:nil];
    if (celula) return celula;
    celula = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    celula.identifier = identificador;
    NSTextField *texto = [NSTextField labelWithString:@""];
    texto.lineBreakMode = NSLineBreakByTruncatingTail;
    texto.translatesAutoresizingMaskIntoConstraints = NO;
    [texto setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [celula addSubview:texto];
    celula.textField = texto;
    [NSLayoutConstraint activateConstraints:@[
        [texto.leadingAnchor constraintEqualToAnchor:celula.leadingAnchor constant:2],
        [texto.trailingAnchor constraintEqualToAnchor:celula.trailingAnchor constant:-2],
        [texto.centerYAnchor constraintEqualToAnchor:celula.centerYAnchor],
    ]];
    return celula;
}
