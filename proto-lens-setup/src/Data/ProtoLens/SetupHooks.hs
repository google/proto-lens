{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StaticPointers #-}

-- Copyright 2016 Google Inc. All Rights Reserved.
--
-- Use of this source code is governed by a BSD-style
-- license that can be found in the LICENSE file or at
-- https://developers.google.com/open-source/licenses/bsd

-- | Helper functions to generate proto files as part of a @SetupHooks.hs@ script.
--
-- These functions assume that the @proto-lens-protoc@ executable is on the
-- PATH, and throw an exception otherwise.  That executable will be installed
-- automatically as part of installing this package; in particular, it should
-- be enough to just list `proto-lens-protoc` in a user package's
-- `build-dependencies`.
--
-- For example, in `foo-bar-proto.cabal`:
--
-- @
-- build-type: Hooks
-- extra-source-files: src/foo/bar.proto
--
-- custom-setup
--   setup-depends: proto-lens-setup
--   build-tool-depends: proto-lens-protoc:proto-lens-protoc
--
-- library
--     exposed-modules: Proto.Foo.Bar, Proto.Foo.Bar_Fields
--     autogen-modules: Proto.Foo.Bar, Proto.Foo.Bar_Fields
--     build-depends: proto-lens-runtime, ...
-- @
--
-- Next, write a @SetupHooks.hs@ file that uses @Data.ProtoLens.SetupHooks@ and specifies the
-- directory containing the `.proto` files.  For example:
--
-- @
-- module SetupHooks where
--
-- import Data.ProtoLens.SetupHooks
--
-- setupHooks :: SetupHooks
-- setupHooks = protoLensSetupHooks "src"
-- @
--
-- Then, when you run `cabal build`, Cabal will generate a Haskell
-- file from each .proto file, and use it as part of building the
-- library/executable/etc.
module Data.ProtoLens.SetupHooks
  ( protoLensSetupHooks,
    protoLensSetupHooksWith,

    -- * Re-exports
    SetupHooks,
  )
where

import Control.Monad.IO.Class (liftIO)
import qualified Data.List.NonEmpty as NonEmpty
import qualified Data.ProtoLens.Common as Common
import Distribution.Compat.Prelude (Binary)
import Distribution.ModuleName (ModuleName)
import qualified Distribution.ModuleName as ModuleName
import Distribution.Simple.Build.Inputs (LocalBuildInfo (..), TargetInfo (targetCLBI, targetComponent))
import Distribution.Simple.Setup (copyDest, copyVerbosity, fromFlag)
import Distribution.Simple.SetupHooks
  ( BuildHooks (preBuildComponentRules),
    Component (..),
    Dependency (FileDependency),
    Dict (Dict),
    InstallHooks (installComponentHook),
    Location (Location),
    PreBuildComponentInputs (..),
    RulesM,
    SetupHooks (buildHooks, installHooks),
    autogenComponentModulesDir,
    exposedModules,
    libBuildInfo,
    mkCommand,
    noBuildHooks,
    noInstallHooks,
    noSetupHooks,
    otherModules,
    registerRule_,
    rules,
    staticRule,
  )
import qualified Distribution.Simple.SetupHooks as Hooks (InstallComponentInputs (..))
import Distribution.Types.Component (componentBuildInfo)
import Distribution.Utils.Path (makeRelativePathEx, makeSymbolicPath)
import GHC.Generics (Generic)

-- | Cabal 'SetupHooks' that auto-generates Haskell files from .proto files which are:
--
-- * Listed in the @.cabal@ file under @extra-source-files@,
--
-- * Located under the given root directory, and
--
-- * Correspond to a module (@"Proto.*"@) in `exposed-modules` or
-- `other-modules` of some component in the @.cabal@ file.
--
-- Writes the generated files to the autogen directory (@dist\/build\/autogen@)
--
-- Throws an exception if the @proto-lens-protoc@ executable is not on the PATH.
protoLensSetupHooks ::
  -- | The root directory under which .proto files can be found.
  FilePath ->
  SetupHooks
protoLensSetupHooks root =
  protoLensSetupHooksWith (Common.getProtos root) root

-- | This behaves the same as 'Distribution.Simple.defaultMain', but
-- auto-generates Haskell files from the .proto files listed. The given .proto
-- files should be under the given root directory.
--
-- Writes the generated files to the autogen directory (@dist\/build\/autogen@)
--
-- Throws an exception if the @proto-lens-protoc@ executable is not on the PATH.
protoLensSetupHooksWith ::
  -- | A function to return a list of .proto files. Takes the Cabal package
  -- description as input. Non-absolute paths are treated as relative to the
  -- provided root directory.
  (LocalBuildInfo -> IO [FilePath]) ->
  -- | The root directory under which .proto files can be found.
  FilePath ->
  SetupHooks
protoLensSetupHooksWith getProtos root =
  noSetupHooks
    { buildHooks =
        noBuildHooks
          { preBuildComponentRules = Just $ rules (static ()) (protoRules getProtos root)
          },
      installHooks = noInstallHooks {installComponentHook = Just (installProtos getProtos root)}
    }

protoRules :: (LocalBuildInfo -> IO [FilePath]) -> FilePath -> PreBuildComponentInputs -> RulesM ()
protoRules getProtos root inputs =
  case NonEmpty.nonEmpty (componentProtoModules (targetComponent (targetInfo inputs))) of
    Nothing -> pure ()
    Just modules -> do
      protoFiles <- liftIO $ getProtos (localBuildInfo inputs)
      registerRule_ "protoc" $
        staticRule
          ( mkCommand
              (static Dict)
              (static runProtoc)
              (ProtocArgs root protoFiles (localBuildInfo inputs))
          )
          [ FileDependency (Location (makeSymbolicPath root) (makeRelativePathEx p))
          | p <- protoFiles
          ]
          (outLoc . ModuleName.toFilePath <$> modules)
  where
    outLoc m =
      Location
        (autogenComponentModulesDir (localBuildInfo inputs) (targetCLBI (targetInfo inputs)))
        (makeRelativePathEx (m <> ".hs"))

installProtos :: (LocalBuildInfo -> IO [FilePath]) -> FilePath -> Hooks.InstallComponentInputs -> IO ()
installProtos getProtos root Hooks.InstallComponentInputs {Hooks.copyFlags = flags, Hooks.localBuildInfo = lbi, Hooks.targetInfo = target} =
  case targetComponent target of
    CLib _ -> do
      let destDir = Common.protoImportsDir (localPkgDescr lbi) lbi (fromFlag (copyDest flags))
      protoFiles <- getProtos lbi
      Common.copyProtosToDataDir (fromFlag (copyVerbosity flags)) root destDir protoFiles
    _ -> pure ()

componentProtoModules :: Component -> [ModuleName]
componentProtoModules component = filter isProtoModule $
  case component of
    CLib l -> exposedModules l <> otherModules (libBuildInfo l)
    _ -> otherModules (componentBuildInfo component)
  where
    isProtoModule m = take 1 (ModuleName.components m) == ["Proto"]

-- protoc arguments need to be serialized due to Cabal-hooks' use of static pointers.
data ProtocArgs = ProtocArgs
  { rootDir :: FilePath,
    protos :: [FilePath],
    localBuildInfo' :: LocalBuildInfo
  }
  deriving stock (Show, Generic)
  deriving anyclass (Binary)

runProtoc :: ProtocArgs -> IO ()
runProtoc (ProtocArgs root protoFiles lbi) = Common.generateSources root lbi protoFiles
