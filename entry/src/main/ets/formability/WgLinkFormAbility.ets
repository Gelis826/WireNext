import { Want } from '@kit.AbilityKit';
import { formBindingData, FormExtensionAbility, formInfo, formProvider } from '@kit.FormKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { createEmptyWidgetData, FormSyncHelper, WgLinkWidgetData } from './FormSyncHelper';

const DOMAIN: number = 0x2026;
const TAG: string = 'WgLinkForm';

/**
 * Form Kit desktop widget Extension supporting 2x2 and 2x4 cards.
 * Never imports backgroundTaskManager/media/camera restricted modules.
 */
export default class WgLinkFormAbility extends FormExtensionAbility {
  onAddForm(want: Want): formBindingData.FormBindingData {
    let formId = '';
    let formName = 'wglink_widget_2x2';
    const params = want.parameters;
    if (params) {
      const idVal = params[formInfo.FormParam.IDENTITY_KEY];
      const nameVal = params[formInfo.FormParam.NAME_KEY];
      if (typeof idVal === 'string') {
        formId = idVal;
      }
      if (typeof nameVal === 'string') {
        formName = nameVal;
      }
    }
    const dim = formName === 'wglink_widget_2x4' ? '2*4' : '2*2';
    hilog.info(DOMAIN, TAG, 'onAddForm id=%{public}s dim=%{public}s', formId, dim);

    if (formId.length > 0) {
      FormSyncHelper.saveForm(this.context, formId, dim).then(() => {
        FormSyncHelper.loadSnapshot(this.context, dim).then((snap: WgLinkWidgetData) => {
          formProvider.updateForm(formId, formBindingData.createFormBindingData(snap)).catch(() => {});
        }).catch(() => {});
      }).catch(() => {});
    }

    return formBindingData.createFormBindingData(createEmptyWidgetData(dim));
  }

  onUpdateForm(formId: string): void {
    FormSyncHelper.getDimension(this.context, formId).then((dim: string) => {
      FormSyncHelper.loadSnapshot(this.context, dim).then((snap: WgLinkWidgetData) => {
        formProvider.updateForm(formId, formBindingData.createFormBindingData(snap)).catch(() => {});
      }).catch(() => {});
    }).catch(() => {});
  }

  onFormEvent(formId: string, message: string): void {
    hilog.info(DOMAIN, TAG, 'onFormEvent id=%{public}s msg=%{public}s', formId, message);
    FormSyncHelper.getDimension(this.context, formId).then((dim: string) => {
      FormSyncHelper.loadSnapshot(this.context, dim).then((snap: WgLinkWidgetData) => {
        formProvider.updateForm(formId, formBindingData.createFormBindingData(snap)).catch(() => {});
      }).catch(() => {});
    }).catch(() => {});
  }

  onRemoveForm(formId: string): void {
    hilog.info(DOMAIN, TAG, 'onRemoveForm id=%{public}s', formId);
    FormSyncHelper.removeForm(this.context, formId).catch(() => {});
  }

  onAcquireFormState(_want: Want): formInfo.FormState {
    return formInfo.FormState.READY;
  }
}
