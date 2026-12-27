import { BookOpen } from 'lucide-react';
import { ArrAppShell, ArrBrowseView } from '@uniseerr/arr-ui';
import { api } from './api/client';
import { ExtensionsView } from './views/ExtensionsView';
import { LibraryView } from './views/LibraryView';
import { QueueView } from './views/QueueView';
import { SettingsView } from './views/SettingsView';

export function App() {
  return (
    <ArrAppShell
      appName="Inkarr"
      libraryNoun="manga"
      AppIcon={BookOpen}
      getAuthStatus={api.getAuthStatus}
      setup={api.setup}
      login={api.login}
      logout={api.logout}
      renderLibrary={() => <LibraryView />}
      renderBrowse={(username, openExtensions) => (
        <ArrBrowseView
          appName="Inkarr"
          username={username}
          onOpenExtensions={openExtensions}
        />
      )}
      renderQueue={(username) => <QueueView username={username} />}
      renderExtensions={() => <ExtensionsView />}
      renderSettings={() => <SettingsView />}
    />
  );
}
