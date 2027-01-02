import { LengthMetrics } from '@kit.ArkUI';
import {
  OcAuthChallengePayload,
  OcAuthChoice,
  OcAuthField,
} from '../models/TunnelModels';

@ComponentV2
export struct OpenConnectAuthSheet {
  @Param challenge: OcAuthChallengePayload = { banner: '', fields: [] };
  @Event onSubmit: (responseJson: string) => void = () => {};
  @Event onCancel: () => void = () => {};

  @Local fieldValues: Map<string, string> = new Map<string, string>();
  @Local version: number = 0;
  @Local errorText: string = '';

  aboutToAppear(): void {
    this.initDefaults();
  }

  @Monitor('challenge')
  onChallengeChanged(): void {
    this.initDefaults();
  }

  private initDefaults(): void {
    const next = new Map<string, string>();
    for (const f of this.challenge.fields) {
      if (f.type === 'select' && f.choices && f.choices.length > 0) {
        const match = f.defaultValue
          ? f.choices.find((c: OcAuthChoice) => c.name === f.defaultValue)
          : undefined;
        next.set(f.name, match ? match.name : f.choices[0].name);
      } else if (f.type === 'text' && f.defaultValue) {
        next.set(f.name, f.defaultValue);
      } else {
        next.set(f.name, '');
      }
    }
    this.fieldValues = next;
    this.errorText = '';
    this.version += 1;
  }

  private setVal(name: string, val: string): void {
    const next = new Map<string, string>(this.fieldValues);
    next.set(name, val);
    this.fieldValues = next;
    this.errorText = '';
    this.version += 1;
  }

  private getVal(name: string): string {
    return this.fieldValues.get(name) ?? '';
  }

  private submitResponse(newGroup: boolean): void {
    if (!newGroup) {
      for (const f of this.challenge.fields) {
        if (f.type === 'text' || f.type === 'password' || f.type === 'token') {
          const val = this.getVal(f.name).trim();
          if (!val) {
            this.errorText = `请输入${f.label || f.name}`;
            return;
          }
        }
      }
    }
    this.errorText = '';
    const payload: Record<string, Object> = {};
    if (newGroup) {
      payload['newGroup'] = true;
    }
    for (const f of this.challenge.fields) {
      const raw = this.getVal(f.name);
      payload[f.name] = f.type === 'text' ? raw.trim() : raw;
    }
    this.onSubmit(JSON.stringify(payload));
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        if (this.challenge.banner.length > 0) {
          Text(this.challenge.banner)
            .fontSize(13)
            .lineHeight(19)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
            .padding({ left: 14, right: 14, top: 10, bottom: 10 })
            .borderRadius(12)
            .backgroundColor($r('app.color.surface_subtle'))
        }

        Column({ space: 12 }) {
          ForEach(this.challenge.fields, (field: OcAuthField) => {
            Column({ space: 6 }) {
              Text(field.label || field.name)
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))

              if (field.type === 'select' && field.choices && field.choices.length > 0) {
                Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
                  ForEach(field.choices, (choice: OcAuthChoice) => {
                    Text(choice.label || choice.name)
                      .fontSize(13)
                      .fontWeight(this.getVal(field.name) === choice.name ? 600 : FontWeight.Medium)
                      .fontColor(
                        this.getVal(field.name) === choice.name
                          ? $r('app.color.icon_fg_on_brand')
                          : $r('app.color.text_primary')
                      )
                      .padding({ left: 14, right: 14, top: 7, bottom: 7 })
                      .borderRadius(16)
                      .backgroundColor(
                        this.getVal(field.name) === choice.name
                          ? $r('app.color.brand')
                          : $r('app.color.surface_subtle')
                      )
                      .onClick(() => {
                        const prev = this.getVal(field.name);
                        this.setVal(field.name, choice.name);
                        if (field.isAuthGroup && prev !== choice.name) {
                          this.submitResponse(true);
                        }
                      })
                  }, (choice: OcAuthChoice) => `${field.name}_${choice.name}`)
                }
                .width('100%')
              } else {
                TextInput({
                  text: this.getVal(field.name),
                  placeholder: field.type === 'token' ? '输入动态口令 / TOTP 验证码' : (field.secondAuth ? '输入二次验证码' : ''),
                })
                  .type(field.type === 'password' || field.type === 'token' || field.secondAuth ? InputType.Password : InputType.Normal)
                  .height(42)
                  .borderRadius(12)
                  .backgroundColor($r('app.color.surface_subtle'))
                  .fontColor($r('app.color.text_primary'))
                  .placeholderColor($r('app.color.text_tertiary'))
                  .onChange((v: string) => { this.setVal(field.name, v); })
              }
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }, (field: OcAuthField) => `${field.name}_${field.type}`)
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_sheet_card'))

        if (this.errorText.length > 0) {
          Text(this.errorText)
            .fontSize(12.5)
            .fontColor($r('app.color.status_failed'))
            .width('100%')
            .padding({ left: 12, right: 12, top: 8, bottom: 8 })
            .borderRadius(10)
            .backgroundColor($r('app.color.status_failed_soft'))
        }

        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(44)
            .borderRadius(22)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.surface_sheet_card'))
            .onClick(() => this.onCancel())

          Button('提交认证')
            .layoutWeight(1.4)
            .height(44)
            .borderRadius(22)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.icon_fg_on_brand'))
            .backgroundColor($r('app.color.brand'))
            .onClick(() => this.submitResponse(false))
        }
        .width('100%')
        .padding({ top: 4, bottom: 20 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 4 })
    }
    .width('100%')
    .scrollBar(BarState.Off)
    .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
  }
}
