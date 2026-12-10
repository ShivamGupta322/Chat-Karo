import { createContext, useContext, useEffect, useSyncExternalStore, type ReactNode } from 'react';
import type { PlaceDirectory } from './placeDirectory';

/** Without a provider no place is known: rooms keep their area code. */
const EMPTY: PlaceDirectory = {
  names: () => [],
  request: () => undefined,
  subscribe: () => () => undefined,
  getVersion: () => 0,
};
const PlacesContext = createContext<PlaceDirectory>(EMPTY);

export function PlacesProvider({
  directory,
  children,
}: {
  directory: PlaceDirectory;
  children: ReactNode;
}): React.JSX.Element {
  return <PlacesContext.Provider value={directory}>{children}</PlacesContext.Provider>;
}

/** Looks up the places of both cells, and answers the names known for any cell so far. */
export function usePlaceNames(
  cell: string | null,
  pending: string | null,
): (geohash: string) => readonly string[] {
  const directory = useContext(PlacesContext);
  useEffect(() => {
    if (cell !== null) directory.request(cell);
  }, [directory, cell]);
  // The cell being moved into, so its name is usually there before the move happens.
  useEffect(() => {
    if (pending !== null) directory.request(pending);
  }, [directory, pending]);
  useSyncExternalStore(directory.subscribe, directory.getVersion);
  return directory.names;
}
