@Component
export struct MediaIconButton {
  @Prop icon: Resource;
  @Prop label: string;
  @Prop color: string = '#F5F8F7';
  @Prop surface: string = '#202627';
  action: () => void = () => {};

  build() {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(this.icon).fontSize(22).fontWeight(FontWeight.Medium)
        .fontColor([this.color])
    }
    .width(48).height(48).padding(0).backgroundColor(this.surface)
    .accessibilityText(this.label)
    .onClick(this.action)
  }
}
