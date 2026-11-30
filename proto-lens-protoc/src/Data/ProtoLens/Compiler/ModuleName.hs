module Data.ProtoLens.Compiler.ModuleName
    ( protoModuleName
    , isValidModuleName
    ) where

import Data.Char (isAlphaNum, isUpper, toUpper)
import Data.List (intercalate)
import System.FilePath

-- | Get the Haskell module name corresponding to a given .proto file.
protoModuleName :: FilePath -> String
protoModuleName path = fixModuleName rawModuleName
  where
    fixModuleName "" = ""
    -- Characters allowed in Bazel filenames but not in module names:
    fixModuleName ('.':c:cs) = '.' : toUpper c : fixModuleName cs
    fixModuleName ('_':c:cs) = toUpper c : fixModuleName cs
    fixModuleName ('-':c:cs) = toUpper c : fixModuleName cs
    fixModuleName (c:cs) = c : fixModuleName cs
    rawModuleName = intercalate "."
                        . (prefix :)
                        . splitDirectories $ dropExtension path

-- | Check whether a string satisfies Haskell's dot-separated @conid@ module
-- name syntax (e.g. @"Proto.Foo.Bar"@).
isValidModuleName :: String -> Bool
isValidModuleName = all isValidComponent . splitDots
  where
    splitDots str = case break (== '.') str of
      (comp, "") -> [comp]
      (comp, _ : rest) -> comp : splitDots rest
    isValidComponent "" = False
    isValidComponent (c:cs) = isUpper c && all isIdentChar cs
    isIdentChar c = isAlphaNum c || c == '_' || c == '\''

prefix :: String
prefix = "Proto"
