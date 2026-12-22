@Component
export struct MediaIconButton {
  @Prop icon: Resource;
  @Prop vector?: Resource;
  @Prop label: string;
  @Prop color: string = '#F5F8F7';
  @Prop surface?: string;
  action: () => void = () => {};

  build() {
    Button({ type: ButtonType.Circle }) {
      if (this.vector) {
        Image(this.vector).width(24).height(24).objectFit(ImageFit.Contain)
      } else {
        SymbolGlyph(this.icon).fontSize(22).fontWeight(FontWeight.Medium)
          .fontColor([this.color])
      }
    }
    .width(48).height(48).padding(0).backgroundColor(this.surface ?? (this.vector ? Color.Transparent : '#202627'))
    .accessibilityText(this.label)
    .onClick(this.action)
  }
}
