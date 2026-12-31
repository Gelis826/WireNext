import { getLegalDocument, LegalDocumentData, LegalDocumentKind, LegalSection } from '../model/LegalDocuments';

/**
 * Pure ArkUI V2 content body for Privacy Policy, User Agreement, and Open-Source Licenses.
 * Designed to mount inside a native bindSheet with semantic light/dark tokens.
 */
@ComponentV2
export struct LegalDocumentSheet {
  @Param docKind: LegalDocumentKind = 'privacy';

  @Computed
  get doc(): LegalDocumentData {
    return getLegalDocument(this.docKind);
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        Text(this.doc.updatedAt)
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
          .padding({ left: 4, right: 4, top: 2, bottom: 2 })

        ForEach(this.doc.sections, (section: LegalSection) => {
          Column({ space: 6 }) {
            Text(section.heading)
              .fontSize(14.5)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .width('100%')
            Text(section.body)
              .fontSize(13)
              .lineHeight(20)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding(16)
          .borderRadius(18)
          .backgroundColor($r('app.color.surface_sheet_card'))
        }, (section: LegalSection) => `${this.docKind}_${section.heading}`)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 4, bottom: 28 })
    }
    .width('100%')
    .align(Alignment.TopStart)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .nestedScroll({
      scrollForward: NestedScrollMode.PARENT_FIRST,
      scrollBackward: NestedScrollMode.SELF_FIRST,
    })
  }
}
