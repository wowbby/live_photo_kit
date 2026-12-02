import UIAbility from '@ohos.app.ability.UIAbility';
import common from '@ohos.app.ability.common';
import AbilityLifecycleCallback from '@ohos.app.ability.AbilityLifecycleCallback';
import {
  AbilityAware, AbilityPluginBinding, FlutterPlugin, FlutterPluginBinding
} from '@ohos/flutter_ohos';
import { MediaChannel } from './media/MediaChannel';
import { InlineMotionFactory } from './media/InlineMotionView';
import { EmbeddedPhotoPickerFactory } from './media/EmbeddedPhotoPicker';

/** Registers media channels and releases ability-scoped resources on detach. */
export default class LivePhotoKitPlugin implements FlutterPlugin, AbilityAware {
  private binding?: FlutterPluginBinding;
  private ability?: UIAbility;
  private mediaChannel?: MediaChannel;
  private inlineFactory?: InlineMotionFactory;
  private pickerFactory?: EmbeddedPhotoPickerFactory;
  private applicationContext?: common.ApplicationContext;
  private lifecycleId?: number;

  getUniqueClassName(): string { return 'LivePhotoKitPlugin'; }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.binding = binding;
    this.pickerFactory = new EmbeddedPhotoPickerFactory((): common.UIAbilityContext => {
      if (!this.ability) throw new Error('照片选择需要前台 Ability。');
      return this.ability.context;
    }, binding.getBinaryMessenger(), (uri: string): void => {
      if (!this.mediaChannel) throw new Error('媒体通道已关闭。');
      this.mediaChannel.authorizePickedUri(uri);
    });
    binding.getPlatformViewRegistry().registerViewFactory(
      'live_photo_kit/photo_picker', this.pickerFactory);
    this.inlineFactory = new InlineMotionFactory((): common.UIAbilityContext => {
      if (!this.ability) throw new Error('动态预览需要前台 Ability。');
      return this.ability.context;
    }, binding.getBinaryMessenger(), (): MediaChannel => {
      if (!this.mediaChannel) throw new Error('媒体通道已关闭。');
      return this.mediaChannel;
    });
    binding.getPlatformViewRegistry().registerViewFactory(
      'live_photo_kit/inline_motion', this.inlineFactory);
  }

  onAttachedToAbility(binding: AbilityPluginBinding): void {
    this.onDetachedFromAbility();
    const ability = binding.getAbility();
    this.ability = ability;
    if (!this.binding) return;
    this.mediaChannel = new MediaChannel(ability.context, this.binding.getBinaryMessenger());
    this.applicationContext = ability.context.getApplicationContext();
    const callbacks: AbilityLifecycleCallback = {
      onAbilityContinue: (_ability: UIAbility): void => {},
      onAbilityCreate: (_ability: UIAbility): void => {},
      onWindowStageCreate: (_ability: UIAbility): void => {},
      onWindowStageActive: (_ability: UIAbility): void => {},
      onWindowStageInactive: (_ability: UIAbility): void => {},
      onWindowStageDestroy: (_ability: UIAbility): void => {},
      onAbilityDestroy: (current: UIAbility): void => {
        if (current === this.ability) this.onDetachedFromAbility();
      },
      onAbilityForeground: (current: UIAbility): void => {
        if (current === this.ability) current.context.eventHub.emit('livePhotoForeground');
      },
      onAbilityBackground: (current: UIAbility): void => {
        if (current === this.ability) {
          this.inlineFactory?.stopViews();
          current.context.eventHub.emit('livePhotoBackground');
        }
      }
    };
    this.lifecycleId = this.applicationContext.on('abilityLifecycle', callbacks);
  }

  onDetachedFromAbility(): void {
    // Factory survives an ability reattachment; its views and callbacks do not.
    this.pickerFactory?.disposeViews();
    this.inlineFactory?.disposeViews();
    this.mediaChannel?.dispose();
    this.mediaChannel = undefined;
    if (this.applicationContext && this.lifecycleId !== undefined) {
      this.applicationContext.off('abilityLifecycle', this.lifecycleId).catch(() => {});
    }
    this.lifecycleId = undefined;
    this.applicationContext = undefined;
    this.ability = undefined;
  }

  onDetachedFromEngine(_binding: FlutterPluginBinding): void {
    this.onDetachedFromAbility();
    this.pickerFactory = undefined;
    this.inlineFactory = undefined;
    this.binding = undefined;
  }
}
